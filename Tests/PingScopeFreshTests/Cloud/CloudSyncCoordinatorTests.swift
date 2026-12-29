import CloudKit
import XCTest
import PingScopeCore
import PingScopeObjCExceptionBoundary
@testable import PingScopeCloudSync

// SwiftPM tests cover CKSyncEngineBoundary orchestration through an injected
// CloudKitEngineHosting edge. The production adapter's entitled CKContainer,
// live send/fetch, and subscription handling require an on-device/Xcode smoke.

final class CloudSyncCoordinatorTests: XCTestCase {

    func testInitialHostUploadFetchesFirstAndPreservesExplicitUnknownHostEdit() async throws {
        for hasExplicitEdit in [false, true] {
            let original = HostConfig(displayName: "Persisted A", address: "initial.example")
            let fixture = makeServiceFixture(hosts: [original])
            addTeardownBlock {
                await fixture.service.setEnabled(false, hosts: [])
                fixture.cleanup()
            }
            let now = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
            var peer = original
            peer.displayName = "Newer peer B"
            let peerTime = now.addingTimeInterval(-10)
            let peerRecord = try MonitoredHostRecordMapper.record(from: peer, modifiedAt: peerTime)
            var local = original
            if hasExplicitEdit {
                local.displayName = "Explicit local C before first enable"
                try fixture.hostStore.save(SharedHostStoreState(hosts: [local]))
                await fixture.service.reserveHostEdits([local], modifiedAt: now)
                let uploadedWhileOff = await fixture.service.uploadHosts([local], modifiedAt: now)
                XCTAssertFalse(uploadedWhileOff)
            }
            let service = fixture.service
            await fixture.boundary.setStartHandler { [weak service] in
                guard let service, await service.applyRemoteChanges(records: [peerRecord]) else {
                    throw CloudSyncBoundaryError.remoteApplyFailed
                }
            }

            await service.setEnabled(true, hosts: [local])

            let expected = hasExplicitEdit ? local : peer
            XCTAssertEqual(fixture.hostStore.load().state?.hosts, [expected])
            let sent = await fixture.boundary.uploadedHostVersions()
            XCTAssertEqual(sent.map(\.config), [expected],
                           "initial publication is independent of the Mac observation cache")
            XCTAssertEqual(sent.map(\.modifiedAt), [hasExplicitEdit ? now : peerTime],
                           "only an actual edit may outrank the peer before first enable")
        }
    }

    func testUnacknowledgedPreDeletionFloorCannotBlockPeerEditsAfterRestart() async throws {
        let original = HostConfig(displayName: "Original", address: "recreated-after-restart.example")
        let fixture = makeServiceFixture(hosts: [original], failingUploadAttempts: [2])
        addTeardownBlock {
            await fixture.service.setEnabled(false, hosts: [])
            fixture.cleanup()
        }
        await fixture.service.setEnabled(true, hosts: [original])
        let now = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
        let priorFloor = now.addingTimeInterval(3_600)
        var priorEdit = original
        priorEdit.displayName = "Unacknowledged old incarnation"
        let priorOrder = CloudSyncHostSnapshotOrder()
        try fixture.hostStore.save(SharedHostStoreState(hosts: [priorEdit]))
        await fixture.service.reserveHostEdits([priorEdit], modifiedAt: priorFloor, snapshotOrder: priorOrder)
        let confirmed = await fixture.service.uploadHosts([priorEdit], modifiedAt: priorFloor, snapshotOrder: priorOrder)
        XCTAssertFalse(confirmed)
        await fixture.service.setEnabled(false, hosts: [])
        try fixture.hostStore.save(SharedHostStoreState(hosts: []))
        await fixture.service.markHostDeletion(original.id)

        // Quit after marking D, before sending it. The recreated registry has
        // the durable floor and tombstone but no process-local reservation.
        let restarted = makeServiceFixture(hosts: [], hostStore: fixture.hostStore, suiteName: fixture.suiteName)
        addTeardownBlock { await restarted.service.setEnabled(false, hosts: []) }
        await restarted.service.setEnabled(true, hosts: [])
        let deletions = await restarted.boundary.uploadedDeletionIDs()
        XCTAssertEqual(deletions, [original.id])
        XCTAssertEqual(fixture.hostStore.load().state?.hosts, [])

        var peer = original
        peer.displayName = "Peer recreation"
        let recreation = try MonitoredHostRecordMapper.record(from: peer, modifiedAt: now.addingTimeInterval(10))
        let recreated = await restarted.service.applyRemoteChanges(records: [recreation])
        XCTAssertTrue(recreated)
        XCTAssertEqual(fixture.hostStore.load().state?.hosts, [peer])
        peer.displayName = "Separate newer peer edit"
        let next = try MonitoredHostRecordMapper.record(from: peer, modifiedAt: now.addingTimeInterval(20))
        let updated = await restarted.service.applyRemoteChanges(records: [next])
        XCTAssertTrue(updated)
        XCTAssertEqual(fixture.hostStore.load().state?.hosts, [peer],
                       "the old failed reservation must not defeat a later fetch for the recreated host")

        await restarted.boundary.resetUploads()
        var local = peer
        local.displayName = "Fresh local intent after clock rollback"
        try fixture.hostStore.save(SharedHostStoreState(hosts: [local]))
        let localOrder = CloudSyncHostSnapshotOrder()
        await restarted.service.reserveHostEdits([local], modifiedAt: now.addingTimeInterval(-120), snapshotOrder: localOrder)
        let saved = await restarted.service.uploadHosts([local], modifiedAt: now, snapshotOrder: localOrder)
        XCTAssertTrue(saved)
        let sent = await restarted.boundary.uploadedHostVersions()
        XCTAssertEqual(sent.map(\.config), [local])
        XCTAssertGreaterThan(try XCTUnwrap(sent.first).modifiedAt, priorFloor,
                             "retirement removes conflict protection, never the timestamp mint floor")
    }
    func testPeerRecreationCanAdvanceBelowDeletedIncarnationFloor() async throws {
        for remoteDeletion in [false, true] {
            for restart in [false, true] {
                let original = HostConfig(displayName: "Original", address: "recreated.example")
                let fixture = makeServiceFixture(hosts: [original])
                addTeardownBlock {
                    await fixture.service.setEnabled(false, hosts: [])
                    fixture.cleanup()
                }
                await fixture.service.setEnabled(true, hosts: [original])
                let now = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
                var priorEdit = original
                priorEdit.displayName = "Acknowledged before deletion"
                let priorOrder = CloudSyncHostSnapshotOrder()
                let priorDate = now.addingTimeInterval(3_600)
                try fixture.hostStore.save(SharedHostStoreState(hosts: [priorEdit]))
                await fixture.service.reserveHostEdits([priorEdit], modifiedAt: priorDate, snapshotOrder: priorOrder)
                let uploaded = await fixture.service.uploadHosts([priorEdit], modifiedAt: priorDate, snapshotOrder: priorOrder)
                XCTAssertTrue(uploaded)

                if remoteDeletion {
                    let priorRecord = try MonitoredHostRecordMapper.record(from: priorEdit, modifiedAt: priorDate)
                    let deletion = CloudSyncRemoteDeletion(recordID: priorRecord.recordID, recordType: priorRecord.recordType)
                    let applied = await fixture.service.applyRemoteChanges(records: [], deletions: [deletion])
                    XCTAssertTrue(applied)
                } else {
                    try fixture.hostStore.save(SharedHostStoreState(hosts: []))
                    await fixture.service.deleteHost(id: original.id)
                }
                XCTAssertEqual(fixture.hostStore.load().state?.hosts, [])

                let receiverService: PingScopeCloudSyncService
                if restart {
                    await fixture.service.setEnabled(false, hosts: [])
                    let recreated = makeServiceFixture(hosts: [], hostStore: fixture.hostStore, suiteName: fixture.suiteName)
                    addTeardownBlock { await recreated.service.setEnabled(false, hosts: []) }
                    receiverService = recreated.service
                } else {
                    receiverService = fixture.service
                }
                var peer = priorEdit
                peer.displayName = "Peer recreation"
                let recreation = try MonitoredHostRecordMapper.record(from: peer, modifiedAt: now.addingTimeInterval(10))
                let recreated = await receiverService.applyRemoteChanges(records: [recreation])
                XCTAssertTrue(recreated)
                XCTAssertEqual(fixture.hostStore.load().state?.hosts, [peer])
                peer.displayName = "Newer peer edit"
                let laterEdit = try MonitoredHostRecordMapper.record(from: peer, modifiedAt: now.addingTimeInterval(20))
                let updated = await receiverService.applyRemoteChanges(records: [laterEdit])
                XCTAssertTrue(updated)
                XCTAssertEqual(fixture.hostStore.load().state?.hosts, [peer],
                               "a deleted incarnation's reserved floor must not reject the recreated host's next peer edit")
                await receiverService.setEnabled(false, hosts: [])
            }
        }
    }

    func testUnrelatedHostEditDoesNotBlockIntermediatePeerVersionWithANewTimestamp() async throws {
        let original = HostConfig(displayName: "Original A", address: "a.example")
        let other = HostConfig(displayName: "Original B", address: "b.example")
        let fixture = makeServiceFixture(hosts: [original, other])
        defer { fixture.cleanup() }
        await fixture.service.setEnabled(true, hosts: [original, other])
        await fixture.boundary.resetUploads()
        let now = Date()
        var edit = original
        edit.displayName = "Pending A"
        var otherEdit = other
        otherEdit.displayName = "Changed B"
        try fixture.hostStore.save(SharedHostStoreState(hosts: [edit, other]))
        await fixture.service.reserveHostEdits([edit], modifiedAt: now.addingTimeInterval(10))
        try fixture.hostStore.save(SharedHostStoreState(hosts: [edit, otherEdit]))
        await fixture.service.reserveHostEdits([edit, otherEdit], modifiedAt: now.addingTimeInterval(30))

        var peer = original
        peer.displayName = "Intermediate peer A"
        let record = try MonitoredHostRecordMapper.record(from: peer, modifiedAt: now.addingTimeInterval(20))
        let applied = await fixture.service.applyRemoteChanges(records: [record])
        XCTAssertTrue(applied)
        XCTAssertEqual(fixture.hostStore.load().state?.hosts, [peer, otherEdit],
                       "B's save must not give older pending A a timestamp above the peer")
        let uploaded = await fixture.service.uploadHosts([edit, otherEdit], modifiedAt: now.addingTimeInterval(30))
        XCTAssertTrue(uploaded)
        let sent = await fixture.boundary.uploadedHostVersions()
        XCTAssertEqual(sent.map(\.config), [otherEdit], "the stale A capture must not reach the wire after peer acceptance")
        await fixture.service.setEnabled(false, hosts: [])
    }

    func testReservedAutomaticGatewayUpdateUploadsAfterReenableWithoutRevivingOlderCapture() async throws {
        let original = HostConfig(displayName: "Default Gateway", address: "192.168.10.1", tier: .localGateway)
        let fixture = makeServiceFixture(hosts: [original])
        defer { fixture.cleanup() }
        await fixture.service.setEnabled(true, hosts: [original])
        let now = Date()
        var explicitEdit = original
        explicitEdit.interval = .seconds(7)
        let explicitOrder = CloudSyncHostSnapshotOrder()
        try fixture.hostStore.save(SharedHostStoreState(hosts: [explicitEdit]))
        await fixture.service.reserveHostEdits([explicitEdit], modifiedAt: now.addingTimeInterval(10), snapshotOrder: explicitOrder)
        let explicitUploaded = await fixture.service.uploadHosts([explicitEdit], modifiedAt: now.addingTimeInterval(10), snapshotOrder: explicitOrder)
        XCTAssertTrue(explicitUploaded)
        await fixture.service.setEnabled(false, hosts: [])
        await fixture.boundary.resetUploads()

        var detected = explicitEdit
        detected.address = "192.168.20.1"
        try fixture.hostStore.save(SharedHostStoreState(hosts: [detected]))
        let gatewayOrder = CloudSyncHostSnapshotOrder()
        let gatewayTime = now.addingTimeInterval(20)
        // The iOS gateway persistence hook must make this reservation even
        // while disabled; its network send cannot acknowledge the change yet.
        await fixture.service.reserveHostEdits([detected], modifiedAt: gatewayTime, snapshotOrder: gatewayOrder)
        let disabledUpload = await fixture.service.uploadHosts([detected], modifiedAt: gatewayTime, snapshotOrder: gatewayOrder)
        XCTAssertFalse(disabledUpload)
        await fixture.service.setEnabled(true, hosts: [detected])
        let recovered = await fixture.boundary.uploadedHostVersions()
        XCTAssertEqual(recovered.map(\.config), [detected])
        XCTAssertEqual(recovered.first?.modifiedAt, gatewayTime)
        let attemptsBeforeStale = await fixture.boundary.uploadAttemptCount()
        let staleSkipped = await fixture.service.uploadHosts([explicitEdit], modifiedAt: now.addingTimeInterval(10), snapshotOrder: explicitOrder)
        XCTAssertTrue(staleSkipped)
        let attemptsAfterStale = await fixture.boundary.uploadAttemptCount()
        XCTAssertEqual(attemptsAfterStale, attemptsBeforeStale, "reenabling must not reopen the older explicit gateway snapshot")
        await fixture.service.setEnabled(false, hosts: [])
    }

    func testDeletionValidatorRechecksOwnershipInsideQueuedWorkerBeforeWireSubmission() async throws {
        let suite = "CloudDeletionValidation.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let registry = CloudSyncHostVersionRegistry(suiteName: suite)
        let ids = [UUID(), UUID()]
        let order = CloudSyncHostSnapshotOrder()
        let capturedOrders = Dictionary(uniqueKeysWithValues: ids.map { ($0, order) })
        for id in ids { await registry.markPendingDeletion(id, snapshotOrder: order) }
        let recordIDs = ids.map { CKRecord.ID(recordName: $0.uuidString, zoneID: PingScopeCloudKitModel.zoneID) }
        let priorSend = DeferredCancellationGate()
        let worker = DeferredCancellationGate()
        let calls = LockedCounter()
        let boundary = RecordingCloudSyncBoundary(failingUploadAttempts: [])
        await boundary.setUploadHandler { await priorSend.run() }
        let coordinator = PingScopeCloudSyncCoordinator(boundary: boundary)
        await coordinator.setEnabled(true)
        let firstFinished = XCTestExpectation(description: "earlier queued send finishes")
        let first = Task {
            let result = try? await coordinator.upload(samples: [.success(hostID: UUID(), latency: .milliseconds(1))], hosts: [])
            firstFinished.fulfill()
            return result
        }
        addTeardownBlock {
            await priorSend.release()
            await worker.release()
            first.cancel()
            await coordinator.setEnabled(false)
        }
        try await waitUntil { await priorSend.hasStarted() }
        let secondFinished = XCTestExpectation(description: "validated queued deletion finishes")
        let second = Task {
            let result = try? await coordinator.uploadWithConfirmation(
                samples: [], hosts: [], deletions: recordIDs,
                hostVersionsValidator: { hosts in
                    await worker.run()
                    return hosts
                },
                deletionsValidator: { candidates in
                    calls.increment()
                    let liveIDs = await registry.pendingDeletions(matching: capturedOrders)
                    return candidates.filter { UUID(uuidString: $0.recordName).map(liveIDs.contains) == true }
                }
            )
            secondFinished.fulfill()
            return result
        }
        addTeardownBlock {
            await priorSend.release()
            await worker.release()
            second.cancel()
            await coordinator.setEnabled(false)
        }
        await priorSend.release()
        try await waitUntil { await worker.hasStarted() }
        XCTAssertEqual(calls.value(), 0, "deletion ownership must not be cached before the queued worker's awaits")
        await registry.confirmDeletion(ids[0], snapshotOrder: order)
        await worker.release()
        guard await XCTWaiter.fulfillment(of: [firstFinished, secondFinished], timeout: 2) == .completed else {
            return XCTFail("queued sends must finish after releasing both gates")
        }
        let confirmation = await second.value
        XCTAssertEqual(calls.value(), 1)
        XCTAssertEqual(confirmation?.requestedRecordIDs, [recordIDs[1]])
        XCTAssertEqual(confirmation?.confirmedRecordIDs, [recordIDs[1]])
        let attemptedIDs = await boundary.attemptedDeletionIDs()
        XCTAssertEqual(attemptedIDs, [ids[1]], "only the still-owned tombstone reaches the wire")
        await coordinator.setEnabled(false)
    }

    func testSuspendedDeletionValidatorRechecksDisableAndCallerCancellation() async throws {
        for cancelCaller in [false, true] {
            let gate = DeferredCancellationGate()
            let boundary = RecordingCloudSyncBoundary(failingUploadAttempts: [])
            let coordinator = PingScopeCloudSyncCoordinator(boundary: boundary)
            await coordinator.setEnabled(true)
            let id = CKRecord.ID(recordName: UUID().uuidString, zoneID: PingScopeCloudKitModel.zoneID)
            let finished = XCTestExpectation(description: "invalidated deletion validation finishes")
            let upload = Task {
                let result = try? await coordinator.uploadWithConfirmation(
                    samples: [], hosts: [], deletions: [id],
                    deletionsValidator: { ids in
                        await gate.run()
                        return ids
                    }
                )
                finished.fulfill()
                return result
            }
            addTeardownBlock {
                await gate.release()
                upload.cancel()
                await coordinator.setEnabled(false)
            }
            try await waitUntil { await gate.hasStarted() }
            if cancelCaller {
                upload.cancel()
            } else {
                await coordinator.setEnabled(false)
            }
            await gate.release()
            guard await XCTWaiter.fulfillment(of: [finished], timeout: 2) == .completed else {
                return XCTFail("validation must retire after disable or cancellation")
            }
            let result = await upload.value
            let attemptedIDs = await boundary.attemptedDeletionIDs()
            XCTAssertNil(result)
            XCTAssertTrue(attemptedIDs.isEmpty, "lifecycle and cancellation must be rechecked after awaiting deletion validation")
            await coordinator.setEnabled(false)
        }
    }

    func testDeleteConfirmationRetainsEachServerRetryHint() async {
        let state = PingScopeCKSyncEngineDelegateState()
        let ids = (0..<3).map { _ in
            CKRecord.ID(recordName: UUID().uuidString, zoneID: PingScopeCloudKitModel.zoneID)
        }
        await state.setActive(true)
        await state.prepare(records: [], deletions: ids)
        await state.recordDeleteSuccess([ids[0]])
        await state.recordDeleteFailures([
            ids[1]: CKError(.requestRateLimited, userInfo: [CKErrorRetryAfterKey: 120.0]),
            ids[2]: CKError(.serviceUnavailable, userInfo: [CKErrorRetryAfterKey: 180.0])
        ])

        let confirmation = await state.consumeDeleteConfirmation(for: ids)

        XCTAssertEqual(confirmation.confirmedIDs, [ids[0]])
        XCTAssertEqual(Set(confirmation.failures.keys), Set(ids.suffix(2)))
        XCTAssertEqual(confirmation.failures[ids[1]]?.retryAfterSeconds, 120)
        XCTAssertEqual(confirmation.failures[ids[2]]?.retryAfterSeconds, 180)
        let consumedAgain = await state.consumeDeleteConfirmation(for: ids)
        XCTAssertTrue(consumedAgain.failures.isEmpty, "later attempts cannot reuse an earlier server retry hint")
    }

    func testDeleteUnknownItemClearsEarlierFailureInSameSend() async {
        let state = PingScopeCKSyncEngineDelegateState()
        let id = CKRecord.ID(recordName: UUID().uuidString, zoneID: PingScopeCloudKitModel.zoneID)
        await state.setActive(true)
        await state.prepare(records: [], deletions: [id])
        await state.recordDeleteFailures([id: CKError(.networkFailure)])
        await state.recordDeleteFailures([id: CKError(.unknownItem)])

        let failure = await state.deleteFailure(for: [id])
        XCTAssertNil(failure, "a later confirmed absence must replace an earlier transient failure")
        let confirmation = await state.consumeDeleteConfirmation(for: [id])
        XCTAssertTrue(confirmation.allConfirmed)
        let counts = await state.cacheCounts()
        XCTAssertEqual(counts.awaitingDeletions, 0)
        XCTAssertEqual(counts.confirmedDeletions, 0)
        XCTAssertEqual(counts.failedDeletions, 0)
    }

    func testDeleteConfirmationRetainsPositiveIDsWhenPeerFails() async {
        let state = PingScopeCKSyncEngineDelegateState()
        let ids = (0..<3).map { _ in
            CKRecord.ID(recordName: UUID().uuidString, zoneID: PingScopeCloudKitModel.zoneID)
        }
        await state.setActive(true)
        await state.prepare(records: [], deletions: ids)
        await state.recordDeleteSuccess([ids[0]])
        await state.recordDeleteFailures([
            ids[1]: CKError(.unknownItem),
            ids[2]: CKError(.permissionFailure)
        ])

        let confirmation = await state.consumeDeleteConfirmation(for: ids)

        XCTAssertEqual(confirmation.confirmedIDs, Set(ids.prefix(2)))
        XCTAssertEqual(confirmation.failure?.code, .permissionFailure)
        XCTAssertEqual(confirmation.failures[ids[2]]?.code, .permissionFailure)
        XCTAssertEqual(Set(confirmation.failures.keys), [ids[2]])
        XCTAssertFalse(confirmation.allConfirmed)
        let consumedAgain = await state.consumeDeleteConfirmation(for: ids)
        XCTAssertTrue(consumedAgain.confirmedIDs.isEmpty, "a later attempt cannot reuse old acknowledgements")
        XCTAssertNil(consumedAgain.failure)
        XCTAssertTrue(consumedAgain.failures.isEmpty)
    }

    func testBoundaryReturnsOnlyIndividuallyConfirmedDeletions() async throws {
        let fixture = makeRealBoundaryFixture()
        defer { PingScopeCKSyncEngineDelegate.clearPersistedState(for: fixture.stateKey) }
        try await fixture.boundary.start()
        let ids = (0..<2).map { _ in
            CKRecord.ID(recordName: UUID().uuidString, zoneID: PingScopeCloudKitModel.zoneID)
        }
        fixture.host.setSendHook { delegate in
            await delegate.recordDeleteSuccess([ids[0]])
        }
        let partial = try await fixture.boundary.upload(records: [], deletions: ids)
        XCTAssertEqual(partial.requestedRecordIDs, Set(ids))
        XCTAssertEqual(partial.confirmedRecordIDs, [ids[0]])
        XCTAssertFalse(partial.allRecordsConfirmed, "one confirmed deletion cannot acknowledge another tombstone")
        fixture.host.setSendHook { delegate in
            await delegate.recordDeleteSuccess(ids)
        }
        let complete = try await fixture.boundary.upload(records: [], deletions: ids)
        XCTAssertEqual(complete.confirmedRecordIDs, Set(ids))
        XCTAssertTrue(complete.allRecordsConfirmed)
        await fixture.boundary.stop()
    }

    func testPartialDeletionConfirmationPreservesSampleSaveResults() async throws {
        let samples = (0..<2).map { _ in PingResult.success(hostID: UUID(), latency: .milliseconds(1)) }
        let records = samples.map { PingSampleRecordMapper.record(from: $0) }
        let fixture = makeRealBoundaryFixture(failedRecordSaveIDs: [records[1].recordID])
        defer { PingScopeCKSyncEngineDelegate.clearPersistedState(for: fixture.stateKey) }
        try await fixture.boundary.start()
        let deletions = (0..<2).map { _ in
            CKRecord.ID(recordName: UUID().uuidString, zoneID: PingScopeCloudKitModel.zoneID)
        }
        fixture.host.setSendHook { delegate in
            await delegate.recordDeleteSuccess([deletions[0]])
        }

        let confirmation = try await fixture.boundary.upload(records: records, deletions: deletions)

        XCTAssertEqual(confirmation.requestedRecordIDs, Set(records.map(\.recordID) + deletions))
        XCTAssertEqual(confirmation.confirmedRecordIDs, [records[0].recordID, deletions[0]])
        XCTAssertEqual(Set(confirmation.failedRecordSaveErrors.keys), [records[1].recordID])
        XCTAssertEqual(confirmation.failedRecordSaveErrors[records[1].recordID]?.code, .networkFailure)
        XCTAssertFalse(confirmation.allRecordsConfirmed)
        await fixture.boundary.stop()
    }

    func testMetadataFailureDefersRemoteHostUntilStorageRecovers() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let blocker = directory.appendingPathComponent("blocked")
        try Data().write(to: blocker)
        let history = SQLiteHistoryStore(url: blocker.appendingPathComponent("History.sqlite"))
        let suite = "CloudSyncHostApplyFailure.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let local = HostConfig(displayName: "Local", address: "local.example")
        var remote = local
        remote.displayName = "Remote edit"
        let hosts = LockedSharedHostStore(state: SharedHostStoreState(hosts: [local]))
        let service = PingScopeCloudSyncService(
            historyStore: history, hostStore: hosts,
            boundary: RecordingCloudSyncBoundary(failingUploadAttempts: []),
            recordBuilder: DefaultCloudSyncRecordBuilder(), registrySuiteName: suite
        )
        let record = try MonitoredHostRecordMapper.record(from: remote, modifiedAt: Date())

        let failed = await service.applyRemoteChanges(records: [record])
        XCTAssertFalse(failed)
        XCTAssertEqual(hosts.load().state?.hosts, [local])
        try FileManager.default.removeItem(at: blocker)
        let recovered = await service.applyRemoteChanges(records: [record])
        XCTAssertTrue(recovered)
        XCTAssertEqual(hosts.load().state?.hosts, [remote])
    }

    func testRemoteApplyFailureRetainsCheckpointAcrossReactivationAndThenClearsIt() async throws {
        let stateKey = "CloudSyncReplay.\(UUID().uuidString)"
        defer { PingScopeCKSyncEngineDelegate.clearPersistedState(for: stateKey) }
        let checkpoint = Data("last applied token".utf8)
        let advanced = Data("token advanced during fetch".utf8)
        UserDefaults.standard.set(checkpoint, forKey: stateKey)
        let attempts = LockedCounter()
        let fixture = makeRealBoundaryFixture(stateKey: stateKey, onRemoteChanges: { _, _ in
            attempts.increment()
            if attempts.value() == 1 { throw CloudSyncBoundaryError.remoteApplyFailed }
        })
        fixture.host.setFetchHook { delegate in
            delegate.beginFetchCheckpoint()
            UserDefaults.standard.set(advanced, forKey: stateKey)
            await delegate.applyRemoteChanges(records: [], deletions: [])
            await delegate.finishFetchCheckpoint(succeeded: true)
        }
        do {
            try await fixture.boundary.start()
            XCTFail("startup must report a local apply failure")
        } catch {
            XCTAssertEqual(error as? CloudSyncBoundaryError, .remoteApplyFailed)
        }
        let reloaded = PingScopeCKSyncEngineDelegate(
            stateKey: stateKey, onRemoteChanges: { _, _ in }, onAccountChange: { _, _ in }
        )
        XCTAssertEqual(reloaded.restoredStateData(), checkpoint, "relaunch must replay the pre-fetch token")

        try await fixture.boundary.start()

        XCTAssertEqual(attempts.value(), 2)
        XCTAssertEqual(reloaded.restoredStateData(), advanced)
        XCTAssertFalse(UserDefaults.standard.bool(forKey: stateKey + ".RequiresReplay"))
        XCTAssertNil(UserDefaults.standard.data(forKey: stateKey + ".FetchCheckpoint"))
        await fixture.boundary.stop()
    }

    func testRuntimeApplyFailureAutomaticallyReplaysThroughCoordinatorRecovery() async throws {
        let stateKey = "CloudSyncRuntimeReplay.\(UUID().uuidString)"
        defer { PingScopeCKSyncEngineDelegate.clearPersistedState(for: stateKey) }
        let attempts = LockedCounter()
        let fixture = makeRealBoundaryFixture(stateKey: stateKey, onRemoteChanges: { _, _ in
            attempts.increment()
            if attempts.value() == 1 { throw CloudSyncBoundaryError.remoteApplyFailed }
        })
        let coordinator = PingScopeCloudSyncCoordinator(boundary: fixture.boundary)
        let recovered = AsyncFirstResult<Bool>()
        await coordinator.setRecoveryHandler { await recovered.finish(true) }
        await coordinator.setEnabled(true)
        let currentDelegate = await fixture.host.latestDelegate()
        let original = try XCTUnwrap(currentDelegate)
        let checkpoint = Data("last applied runtime token".utf8)
        UserDefaults.standard.set(checkpoint, forKey: stateKey)
        fixture.host.setFetchHook { delegate in
            XCTAssertEqual(delegate.restoredStateData(), checkpoint)
            delegate.beginFetchCheckpoint()
            await delegate.applyRemoteChanges(records: [], deletions: [])
            await delegate.finishFetchCheckpoint(succeeded: true)
        }

        let applied = await original.applyRemoteChanges(records: [], deletions: [])
        XCTAssertFalse(applied)
        await original.setActive(false)
        let outcome = await TimeoutRace.run(.seconds(3)) { try await recovered.value() }

        guard case .success(true) = outcome else {
            await coordinator.setEnabled(false)
            return XCTFail("runtime failure must request coordinator recovery without a user toggle")
        }
        let status = await coordinator.status
        XCTAssertEqual(status, .idle)
        XCTAssertEqual(attempts.value(), 2)
        XCTAssertFalse(UserDefaults.standard.bool(forKey: stateKey + ".RequiresReplay"))
        await coordinator.setEnabled(false)
    }

    func testRuntimeApplyRecoveryDoesNotRestartAfterOptOut() async throws {
        let stateKey = "CloudSyncReplayOptOut.\(UUID().uuidString)"
        defer { PingScopeCKSyncEngineDelegate.clearPersistedState(for: stateKey) }
        let fixture = makeRealBoundaryFixture(stateKey: stateKey, onRemoteChanges: { _, _ in
            throw CloudSyncBoundaryError.remoteApplyFailed
        })
        let recoveryStarted = AsyncFirstResult<Bool>()
        let releaseRecovery = AsyncFirstResult<Void>()
        let recoveryFinished = AsyncFirstResult<Bool>()
        let coordinator = PingScopeCloudSyncCoordinator(
            boundary: RecoveryRetirementObservingBoundary(
                boundary: fixture.boundary,
                recoveryFinished: recoveryFinished
            )
        )
        await coordinator.setAccountChangeHandler {
            await recoveryStarted.finish(true)
            _ = try? await releaseRecovery.value()
        }
        await coordinator.setEnabled(true)
        let currentDelegate = await fixture.host.latestDelegate()
        let original = try XCTUnwrap(currentDelegate)
        await original.applyRemoteChanges(records: [], deletions: [])

        let started = await TimeoutRace.run(.seconds(3)) { try await recoveryStarted.value() }
        await coordinator.setEnabled(false)
        await releaseRecovery.finish(())
        guard case .success(true) = started else {
            return XCTFail("runtime recovery must reach the pre-restart callback before opt-out")
        }
        // The wrapper observes the complete coordinator callback, including
        // its owned lifecycle task, rather than only releasing the gate.
        let finished = await TimeoutRace.run(.seconds(3)) { try await recoveryFinished.value() }
        guard case .success(true) = finished else {
            return XCTFail("runtime recovery must retire before checking opt-out")
        }

        let status = await coordinator.status
        XCTAssertEqual(status, .off)
        let events = await fixture.host.events()
        XCTAssertEqual(events.filter { if case .createEngine = $0 { return true }; return false }.count, 1)
        let activeHandles = await fixture.host.activeHandleCount()
        XCTAssertEqual(activeHandles, 0)
    }

    func testPersistentRuntimeApplyFailurePausesAfterOneRecoveryAttempt() async throws {
        let stateKey = "CloudSyncPersistentReplayFailure.\(UUID().uuidString)"
        defer { PingScopeCKSyncEngineDelegate.clearPersistedState(for: stateKey) }
        let attempts = LockedCounter()
        let retried = AsyncFirstResult<Bool>()
        let fixture = makeRealBoundaryFixture(stateKey: stateKey, onRemoteChanges: { _, _ in
            attempts.increment()
            if attempts.value() == 2 { await retried.finish(true) }
            throw CloudSyncBoundaryError.remoteApplyFailed
        })
        let coordinator = PingScopeCloudSyncCoordinator(boundary: fixture.boundary)
        await coordinator.setEnabled(true)
        let currentDelegate = await fixture.host.latestDelegate()
        let original = try XCTUnwrap(currentDelegate)
        fixture.host.setFetchHook { delegate in
            await delegate.applyRemoteChanges(records: [], deletions: [])
            await delegate.finishFetchCheckpoint(succeeded: true)
        }

        await original.applyRemoteChanges(records: [], deletions: [])
        let outcome = await TimeoutRace.run(.seconds(3)) { try await retried.value() }
        guard case .success(true) = outcome else {
            await coordinator.setEnabled(false)
            return XCTFail("runtime failure should receive one automatic retry")
        }
        try await waitUntil {
            let status = await coordinator.status
            let activeHandles = await fixture.host.activeHandleCount()
            return status == .failed("remoteApplyFailed") && activeHandles == 0
        }
        let status = await coordinator.status
        XCTAssertEqual(status, .failed("remoteApplyFailed"))
        XCTAssertEqual(attempts.value(), 2, "persistent storage failure must not spin engine restarts")
        XCTAssertTrue(UserDefaults.standard.bool(forKey: stateKey + ".RequiresReplay"))
        await coordinator.setEnabled(false)
    }

    func testRemoteSamplesFilterPendingTombstonesAndReconcileDeletionsDuringApply() async throws {
        let history = TombstoneReceiverHistoryStore()
        let suite = "CloudSyncTombstoneApply.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let service = tombstoneService(history: history, suite: suite)
        let alreadyDeleted = PingResult.success(hostID: UUID(), latency: .milliseconds(1))
        let racingDelete = PingResult.success(hostID: UUID(), latency: .milliseconds(2))
        let visible = PingResult.success(hostID: UUID(), latency: .milliseconds(3))
        await history.markPendingSampleDeletions([alreadyDeleted.id])
        await history.configure(tombstoneDuringUpsert: racingDelete.id)
        await service.applyRemoteChanges(records: [alreadyDeleted, racingDelete, visible].map { PingSampleRecordMapper.record(from: $0) })
        let remaining = await history.storedIDs()
        XCTAssertEqual(remaining, [visible.id])
    }

    func testConfirmedSampleDeletionRemainsDurableUntilEarlierRemoteApplyFinishes() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = "CloudSyncConfirmedDeletionApply.\(UUID().uuidString)"
        addTeardownBlock {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let url = directory.appendingPathComponent("History.sqlite")
        let stored = SQLiteHistoryStore(url: url)
        let beforeWrite = DeferredCancellationGate()
        let afterWrite = DeferredCancellationGate()
        let history = GatedRemoteSQLiteHistoryStore(
            destination: stored, beforeWrite: beforeWrite, afterWrite: afterWrite
        )
        let boundary = RecordingCloudSyncBoundary(failingUploadAttempts: [])
        let service = PingScopeCloudSyncService(
            historyStore: history, hostStore: LockedSharedHostStore(state: SharedHostStoreState(hosts: [])),
            boundary: boundary, recordBuilder: DefaultCloudSyncRecordBuilder(), registrySuiteName: suite
        )
        addTeardownBlock {
            let stopped = await TimeoutRace.run(.seconds(3)) {
                await service.setEnabled(false, hosts: [])
                return true
            }
            guard case .success(true) = stopped else { return XCTFail("service cleanup must finish") }
        }
        addTeardownBlock {
            await beforeWrite.release()
            await afterWrite.release()
        }
        let hostID = UUID()
        let deleted = PingResult.success(hostID: hostID, latency: .milliseconds(1))
        let unaffected = PingResult.success(hostID: hostID, latency: .milliseconds(2))
        try await stored.upsertRemoteSamples([deleted])
        await service.setEnabled(true, hosts: [])
        await service.drainPendingSampleDeletions()
        let records = [deleted, unaffected].map { PingSampleRecordMapper.record(from: $0) }
        let applying = Task { await service.applyRemoteChanges(records: records) }
        defer { applying.cancel() }
        try await waitUntil { await beforeWrite.hasStarted() }
        guard await beforeWrite.hasStarted() else { return }

        // The receiver has checked tombstones, but has not begun the remote
        // SQLite insert. Delete and confirm S while that older apply is held.
        let wrapper = CloudSyncingHistoryStore(destination: history, service: service)
        let drained = await TimeoutRace.run(.seconds(3)) {
            try await wrapper.deleteSamples(ids: [deleted.id])
            await service.drainPendingSampleDeletions()
            return true
        }
        guard case .success(true) = drained else {
            return XCTFail("cloud confirmation must not wait for the held remote apply")
        }
        let confirmedIDs = await boundary.uploadedDeletionIDs()
        XCTAssertEqual(Set(confirmedIDs), [deleted.id])
        let heldTombstones = try await stored.pendingSampleDeletions()
        XCTAssertEqual(heldTombstones, [deleted.id], "positive CloudKit acknowledgement must retain durable suppression while an older apply can write")

        await beforeWrite.release()
        try await waitUntil { await afterWrite.hasStarted() }
        guard await afterWrite.hasStarted() else { return }
        // Inspect a separate connection after the insert committed, before
        // post-write reconciliation. A crash here must not leave S restored.
        let reopened = SQLiteHistoryStore(url: url)
        let committed = await reopened.samples(hostID: hostID, since: .distantPast, limit: 10)
        XCTAssertEqual(Set(committed.map(\.id)), [unaffected.id])
        let durableTombstones = try await reopened.pendingSampleDeletions()
        XCTAssertEqual(durableTombstones, [deleted.id])

        await afterWrite.release()
        let result = await TimeoutRace.run(.seconds(3)) { await applying.value }
        guard case .success(true) = result else { return XCTFail("the reconciled remote apply must succeed") }
        let remaining = await stored.samples(hostID: hostID, since: .distantPast, limit: 10)
        let pending = try await stored.pendingSampleDeletions()
        XCTAssertEqual(Set(remaining.map(\.id)), [unaffected.id], "a sample without an intervening deletion must still import")
        XCTAssertTrue(pending.isEmpty, "confirmed tombstones clear after the older sample apply finishes")
    }

    func testRemoteApplyDuringCommittedDeletionConfirmationDoesNotRestoreSample() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = "CloudSyncCommittedDeletionApply.\(UUID().uuidString)"
        addTeardownBlock {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let stored = SQLiteHistoryStore(url: directory.appendingPathComponent("History.sqlite"))
        let beforeWrite = DeferredCancellationGate()
        let afterWrite = DeferredCancellationGate()
        let afterConfirmation = DeferredCancellationGate()
        await beforeWrite.release()
        await afterWrite.release()
        let history = GatedRemoteSQLiteHistoryStore(
            destination: stored, beforeWrite: beforeWrite, afterWrite: afterWrite,
            afterConfirmation: afterConfirmation
        )
        let boundary = RecordingCloudSyncBoundary(failingUploadAttempts: [])
        let service = PingScopeCloudSyncService(
            historyStore: history, hostStore: LockedSharedHostStore(state: SharedHostStoreState(hosts: [])),
            boundary: boundary, recordBuilder: DefaultCloudSyncRecordBuilder(), registrySuiteName: suite
        )
        addTeardownBlock {
            let stopped = await TimeoutRace.run(.seconds(3)) {
                await service.setEnabled(false, hosts: [])
                return true
            }
            guard case .success(true) = stopped else { return XCTFail("service cleanup must finish") }
        }
        addTeardownBlock { await afterConfirmation.release() }
        let hostID = UUID()
        let deleted = PingResult.success(hostID: hostID, latency: .milliseconds(1))
        let unaffected = PingResult.success(hostID: hostID, latency: .milliseconds(2))
        try await stored.upsertRemoteSamples([deleted])
        await service.setEnabled(true, hosts: [])
        await service.drainPendingSampleDeletions()
        let wrapper = CloudSyncingHistoryStore(destination: history, service: service)
        try await wrapper.deleteSamples(ids: [deleted.id])
        let draining = Task { await service.drainPendingSampleDeletions() }
        defer { draining.cancel() }
        try await waitUntil { await afterConfirmation.hasStarted() }
        guard await afterConfirmation.hasStarted() else { return }
        let pending = try await stored.pendingSampleDeletions()
        XCTAssertTrue(pending.isEmpty, "the durable clear has committed while its caller is suspended")

        let records = [deleted, unaffected].map { PingSampleRecordMapper.record(from: $0) }
        let applied = await TimeoutRace.run(.seconds(3)) {
            await service.applyRemoteChanges(records: records)
        }
        guard case .success(true) = applied else { return XCTFail("a new apply must not wait for the confirmation caller") }
        let remaining = await stored.samples(hostID: hostID, since: .distantPast, limit: 10)
        XCTAssertEqual(Set(remaining.map(\.id)), [unaffected.id], "in-flight confirmations must suppress stale records before inserting")
        await afterConfirmation.release()
        let drained = await TimeoutRace.run(.seconds(3)) {
            await draining.value
            return true
        }
        guard case .success(true) = drained else { return XCTFail("the confirmation must finish after release") }
    }

    func testTombstoneReadFailureSkipsRemoteWritesAndDeleteFailureKeepsTombstone() async throws {
        let history = TombstoneReceiverHistoryStore()
        let suite = "CloudSyncTombstoneErrors.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let service = tombstoneService(history: history, suite: suite)
        let sample = PingResult.success(hostID: UUID(), latency: .milliseconds(1))
        let record = PingSampleRecordMapper.record(from: sample)
        await history.configure(readFails: true)
        let failedRead = await service.applyRemoteChanges(records: [record])
        XCTAssertFalse(failedRead, "a failed tombstone read must request CloudKit replay")
        let skipped = await history.storedIDs()
        XCTAssertTrue(skipped.isEmpty)

        await history.configure(deleteFails: true)
        await history.append(sample)
        await history.markPendingSampleDeletions([sample.id])
        let deletion = CloudSyncRemoteDeletion(recordID: record.recordID, recordType: record.recordType)
        let failedDelete = await service.applyRemoteChanges(records: [], deletions: [deletion])
        XCTAssertFalse(failedDelete, "a failed local deletion must request CloudKit replay")
        let pending = try await history.pendingSampleDeletions()
        XCTAssertEqual(pending, [sample.id])
        await history.configure()
        let reapplied = await service.applyRemoteChanges(records: [], deletions: [deletion])
        XCTAssertTrue(reapplied)
        let confirmed = try await history.pendingSampleDeletions()
        let rows = await history.storedIDs()
        XCTAssertTrue(confirmed.isEmpty)
        XCTAssertTrue(rows.isEmpty)
    }

    func testCloudErrorSummaryDoesNotUseCustomPayloadDescriptions() {
        enum StorageFailure: Error, CustomStringConvertible {
            case unreadable(String)
            case unavailable
            var description: String { "private record contents" }
        }
        XCTAssertEqual(cloudSyncErrorSummary(StorageFailure.unreadable("private")), "unreadable")
        XCTAssertEqual(cloudSyncErrorSummary(StorageFailure.unavailable), "StorageFailure")
        enum BasicFailure: Error { case unavailable }
        XCTAssertEqual(cloudSyncErrorSummary(BasicFailure.unavailable), "unavailable")
        let failure = NSError(domain: "Storage", code: 17, userInfo: [NSLocalizedDescriptionKey: "private"])
        XCTAssertEqual(cloudSyncErrorSummary(failure), "NSError domain=Storage code=17")
    }

    func testMirroredPruneFailureDoesNotRunUnmirroredFallback() async throws {
        let history = TombstoneReceiverHistoryStore()
        let suite = "CloudSyncPruneFailure.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let service = tombstoneService(history: history, suite: suite)
        await service.setEnabled(true, hosts: [])
        let sample = PingResult.success(hostID: UUID(), latency: .milliseconds(1), timestamp: .distantPast)
        await history.append(sample)
        await history.configure(deleteFails: true)
        await CloudSyncingHistoryStore(destination: history, service: service).prune(olderThan: Date())
        let rows = await history.storedIDs()
        let pending = try await history.pendingSampleDeletions()
        let fallbackCount = await history.pruneCount()
        XCTAssertEqual(rows, [sample.id])
        XCTAssertTrue(pending.isEmpty)
        XCTAssertEqual(fallbackCount, 0)
        await service.setEnabled(false, hosts: [])
    }

    func testMirroredPruneStopsWithoutLocalFallbackWhenAChunkRepeats() async {
        let history = TombstoneReceiverHistoryStore()
        let suite = "CloudSyncPruneStalled.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let service = tombstoneService(history: history, suite: suite)
        await service.setEnabled(true, hosts: [])
        await history.append(.success(hostID: UUID(), latency: .milliseconds(1), timestamp: .distantPast))
        await history.ignoreDeletes()
        await CloudSyncingHistoryStore(destination: history, service: service).prune(olderThan: Date())
        let fallbackCount = await history.pruneCount()
        XCTAssertEqual(fallbackCount, 0)
        await service.setEnabled(false, hosts: [])
    }

    func testDisabledSyncPrunesLocallyWithoutEnumeratingOrDeletingIndividualSamples() async throws {
        let history = TombstoneReceiverHistoryStore()
        let suite = "CloudSyncDisabledPrune.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let service = tombstoneService(history: history, suite: suite)
        let sample = PingResult.success(hostID: UUID(), latency: .milliseconds(1), timestamp: .distantPast)
        await history.append(sample)
        await history.configure(deleteFails: true)

        await CloudSyncingHistoryStore(destination: history, service: service).prune(olderThan: Date())

        let prunes = await history.pruneCount()
        XCTAssertEqual(prunes, 1)
        let pending = try await history.pendingSampleDeletions()
        XCTAssertTrue(pending.isEmpty)
    }

    private func tombstoneService(history: TombstoneReceiverHistoryStore, suite: String) -> PingScopeCloudSyncService {
        PingScopeCloudSyncService(
            historyStore: history, hostStore: LockedSharedHostStore(state: SharedHostStoreState(hosts: [])),
            boundary: RecordingCloudSyncBoundary(failingUploadAttempts: []),
            recordBuilder: DefaultCloudSyncRecordBuilder(), registrySuiteName: suite
        )
    }

    func testMonitoredHostRecordRoundTripPreservesDisplayColorInsideConfigJSON() throws {
        let config = HostConfig(
            id: UUID(),
            displayName: "DNS",
            address: "1.1.1.1",
            displayColor: HostDisplayColor(red: 0.2, green: 0.4, blue: 0.8)
        )

        let record = try MonitoredHostRecordMapper.record(from: config, modifiedAt: .now)
        let mapped = try XCTUnwrap(MonitoredHostRecordMapper.monitoredHost(from: record))

        XCTAssertEqual(mapped.config.displayColor, config.displayColor)
    }

    func testMonitoredHostRecordDecodesMalformedDisplayColorAsAutomaticWithoutDroppingHost() throws {
        let config = HostConfig(id: UUID(), displayName: "DNS", address: "1.1.1.1")
        let record = try MonitoredHostRecordMapper.record(from: config, modifiedAt: .now)
        let configData = try XCTUnwrap(record[PingScopeCloudKitModel.MonitoredHostField.configJSON] as? Data)
        var configObject = try XCTUnwrap(JSONSerialization.jsonObject(with: configData) as? [String: Any])
        configObject["displayColor"] = ["red": 0.2, "green": 0.4]
        record[PingScopeCloudKitModel.MonitoredHostField.configJSON] = try JSONSerialization.data(withJSONObject: configObject) as CKRecordValue

        let mapped = try XCTUnwrap(MonitoredHostRecordMapper.monitoredHost(from: record))

        XCTAssertEqual(mapped.config, config)
        XCTAssertNil(mapped.config.displayColor)
    }

    func testAccountAvailabilityFailureBecomesFailedStatusWithoutStartingEngine() async {
        let boundary = ThrowingAvailabilityCloudSyncBoundary()
        let coordinator = PingScopeCloudSyncCoordinator(boundary: boundary)

        await coordinator.setEnabled(true)

        let status = await coordinator.status
        let startCallCount = await boundary.startCallCount()
        XCTAssertEqual(status, .failed("missingContainerEntitlement"))
        XCTAssertEqual(startCallCount, 0)
    }

    func testLiveCloudKitHostPropagatesDefaultContainerProviderFailure() {
        let host = LiveCloudKitEngineHost(
            containerIdentifier: "iCloud.com.example.Missing",
            containerProvider: ThrowingCloudKitContainerProvider()
        )

        XCTAssertThrowsError(try host.prepareResources()) { error in
            XCTAssertEqual(
                error as? CloudSyncBoundaryError,
                .missingContainerEntitlement("iCloud.com.example.Missing")
            )
        }
    }

    func testLiveCloudKitHostMapsInjectedAccountStatusWithoutConstructingContainer() async throws {
        let availableHost = LiveCloudKitEngineHost(
            containerIdentifier: "iCloud.com.example.Unconstructed",
            containerProvider: ThrowingCloudKitContainerProvider(),
            accountStatus: { .available }
        )
        let unavailableHost = LiveCloudKitEngineHost(
            containerIdentifier: "iCloud.com.example.Unconstructed",
            containerProvider: ThrowingCloudKitContainerProvider(),
            accountStatus: { .noAccount }
        )

        let available = try await availableHost.accountAvailability()
        let unavailable = try await unavailableHost.accountAvailability()

        XCTAssertEqual(available, .privateAccount)
        XCTAssertEqual(unavailable, .unavailable)
    }

    func testLiveCloudKitHostPropagatesTransientAccountStatusFailure() async {
        let host = LiveCloudKitEngineHost(
            containerIdentifier: "iCloud.com.example.Unconstructed",
            containerProvider: ThrowingCloudKitContainerProvider(),
            accountStatus: { throw CKError(.networkFailure) }
        )

        do {
            _ = try await host.accountAvailability()
            XCTFail("Expected the transient account-status failure to be retried by the coordinator")
        } catch let error as CKError {
            XCTAssertEqual(error.code, .networkFailure)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testLiveCloudKitHostPropagatesAccountStatusCancellation() async {
        let host = LiveCloudKitEngineHost(
            containerIdentifier: "iCloud.com.example.Unconstructed",
            containerProvider: ThrowingCloudKitContainerProvider(),
            accountStatus: {
                try await Task.sleep(for: .seconds(60))
                return .available
            }
        )
        let task = Task { try await host.accountAvailability() }
        task.cancel()

        do {
            _ = try await task.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {
            // Expected: cancellation is not an account-unavailable state.
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testLiveCloudKitHostBoundsUnresponsiveAccountStatusCheck() async {
        let host = LiveCloudKitEngineHost(
            containerIdentifier: "iCloud.com.example.Unconstructed",
            containerProvider: ThrowingCloudKitContainerProvider(),
            accountStatus: {
                try await Task.sleep(for: .seconds(60))
                return .available
            },
            accountStatusTimeout: .milliseconds(20)
        )

        do {
            _ = try await host.accountAvailability()
            XCTFail("Expected a bounded account-status timeout")
        } catch let error as CloudSyncBoundaryError {
            XCTAssertEqual(error, .accountStatusTimedOut)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testDefaultContainerProviderRejectsMissingEntitlementBeforeConstruction() {
        var didCreateContainer = false
        let provider = DefaultCloudKitContainerProvider(
            entitledContainerIdentifiers: { [] },
            makeDefaultContainer: {
                didCreateContainer = true
                return CKContainer.default()
            }
        )

        XCTAssertThrowsError(try provider.defaultContainer(for: "iCloud.com.example.Missing")) { error in
            XCTAssertEqual(
                error as? CloudSyncBoundaryError,
                .missingContainerEntitlement("iCloud.com.example.Missing")
            )
        }
        XCTAssertFalse(didCreateContainer)
    }

    func testDefaultContainerProviderConvertsDefaultContainerExceptionIntoMissingEntitlement() {
        let identifier = "iCloud.com.example.Misprovisioned"
        let provider = DefaultCloudKitContainerProvider(
            entitledContainerIdentifiers: { [identifier] },
            makeDefaultContainer: {
                NSException(
                    name: .internalInconsistencyException,
                    reason: "missing signed iCloud entitlement"
                ).raise()
                return CKContainer.default()
            }
        )

        XCTAssertThrowsError(try provider.defaultContainer(for: identifier)) { error in
            XCTAssertEqual(
                error as? CloudSyncBoundaryError,
                .missingContainerEntitlement(identifier)
            )
        }
    }

    func testObjCExceptionBoundaryReturnsNilWhenOperationRaises() {
        let result = PingScopePerformCatchingObjCException {
            NSException(
                name: .internalInconsistencyException,
                reason: "test exception"
            ).raise()
            return NSObject()
        }

        XCTAssertNil(result)
    }

    func testMisprovisionedDefaultContainerPausesRuntimeAndKeepsOptInVisible() async {
        let identifier = "iCloud.com.example.Misprovisioned"
        let provider = DefaultCloudKitContainerProvider(
            entitledContainerIdentifiers: { [identifier] },
            makeDefaultContainer: {
                NSException(
                    name: .internalInconsistencyException,
                    reason: "missing signed iCloud entitlement"
                ).raise()
                return CKContainer.default()
            }
        )
        let engineHost = LiveCloudKitEngineHost(
            containerIdentifier: identifier,
            containerProvider: provider
        )
        let boundary = CKSyncEngineBoundary(
            engineHost: engineHost,
            stateKey: "CloudSyncMisprovisionedContainerTests",
            subscriptionID: "CloudSyncMisprovisionedContainerTests"
        )
        let suiteName = "CloudSyncMisprovisionedContainerTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set(true, forKey: PingScopeCloudSyncPreference.enabledKey)
        let service = PingScopeCloudSyncService(
            historyStore: InMemoryHistoryStore(),
            hostStore: LockedSharedHostStore(state: SharedHostStoreState(hosts: [])),
            boundary: boundary,
            recordBuilder: DefaultCloudSyncRecordBuilder(),
            registrySuiteName: suiteName
        )
        let activation = PingScopeCloudSyncActivationController(
            service: service,
            defaultsSuiteName: suiteName
        )

        let state = await activation.activatePersisted(hosts: [])

        XCTAssertTrue(
            state.isEnabled,
            "below the automatic-failure threshold the persisted preference stays on and must be reported on"
        )
        XCTAssertTrue(state.statusText.contains("missingContainerEntitlement"))
    }

    func testDefaultContainerProviderRejectsUnsignedProcessWithoutConstructingCloudKit() {
        let provider = DefaultCloudKitContainerProvider()

        XCTAssertThrowsError(
            try provider.defaultContainer(for: PingScopeCloudKitModel.containerIdentifier)
        ) { error in
            XCTAssertEqual(
                error as? CloudSyncBoundaryError,
                .missingContainerEntitlement(PingScopeCloudKitModel.containerIdentifier)
            )
        }
    }

    func testFirstPersistedLaunchFailureKeepsPreferenceArmedForNextLaunch() async {
        let suiteName = "CloudSyncLaunchFailureTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set(true, forKey: PingScopeCloudSyncPreference.enabledKey)
        let boundary = ThrowingAvailabilityCloudSyncBoundary()
        let service = PingScopeCloudSyncService(
            historyStore: InMemoryHistoryStore(),
            hostStore: LockedSharedHostStore(state: SharedHostStoreState(hosts: [])),
            boundary: boundary,
            recordBuilder: DefaultCloudSyncRecordBuilder(),
            registrySuiteName: suiteName
        )
        let activation = PingScopeCloudSyncActivationController(
            service: service,
            defaultsSuiteName: suiteName
        )

        let state = await activation.activatePersisted(hosts: [])

        XCTAssertTrue(
            state.isEnabled,
            "below the automatic-failure threshold the returned toggle must match the armed preference"
        )
        XCTAssertTrue(defaults.bool(forKey: PingScopeCloudSyncPreference.enabledKey))
        XCTAssertEqual(defaults.integer(forKey: PingScopeCloudSyncPreference.automaticStartFailureCountKey), 1)
        XCTAssertTrue(state.statusText.contains("retry"))
        XCTAssertTrue(state.statusText.contains("missingContainerEntitlement"))
        let parkedStatus = await service.status()
        XCTAssertEqual(parkedStatus, .off)
        XCTAssertFalse(state.shouldObserveStatus, "The parked engine would overwrite the retry instructions with Off")
    }

    func testAutomaticFailuresRetryUntilThresholdThenDisablePersistedPreference() async {
        let suiteName = "CloudSyncAutomaticRetryTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set(true, forKey: PingScopeCloudSyncPreference.enabledKey)
        let service = RecordingActivationService(status: .failed("transient"))
        let maximumFailures = 3

        for expectedFailureCount in 1..<maximumFailures {
            let activation = PingScopeCloudSyncActivationController(
                service: service,
                defaultsSuiteName: suiteName,
                maximumAutomaticStartFailures: maximumFailures
            )
            let state = await activation.activatePersisted(hosts: [])

            XCTAssertTrue(state.isEnabled)
            XCTAssertTrue(defaults.bool(forKey: PingScopeCloudSyncPreference.enabledKey))
            XCTAssertEqual(
                defaults.integer(forKey: PingScopeCloudSyncPreference.automaticStartFailureCountKey),
                expectedFailureCount
            )
        }

        let finalActivation = PingScopeCloudSyncActivationController(
            service: service,
            defaultsSuiteName: suiteName,
            maximumAutomaticStartFailures: maximumFailures
        )
        _ = await finalActivation.activatePersisted(hosts: [])
        let enableCallCount = await service.enableCallCount()

        XCTAssertFalse(defaults.bool(forKey: PingScopeCloudSyncPreference.enabledKey))
        XCTAssertEqual(enableCallCount, maximumFailures)
    }

    func testProcessDeathAfterPrearmedAttemptPreventsAnotherFatalRetryAtThreshold() async {
        let suiteName = "CloudSyncProcessDeathGuardTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set(true, forKey: PingScopeCloudSyncPreference.enabledKey)
        // This is the durable state a process leaves when it dies after pre-arming
        // its third start attempt and before setEnabled(true) can return.
        defaults.set(3, forKey: PingScopeCloudSyncPreference.automaticStartFailureCountKey)
        let service = RecordingActivationService(status: .idle)
        let activation = PingScopeCloudSyncActivationController(
            service: service,
            defaultsSuiteName: suiteName,
            maximumAutomaticStartFailures: 3
        )

        let state = await activation.activatePersisted(hosts: [])
        let enableCallCount = await service.enableCallCount()
        let disableCallCount = await service.disableCallCount()

        XCTAssertFalse(state.isEnabled)
        XCTAssertFalse(defaults.bool(forKey: PingScopeCloudSyncPreference.enabledKey))
        XCTAssertEqual(enableCallCount, 0)
        XCTAssertEqual(disableCallCount, 1)
    }

    func testPersistedActivationDurablyPrearmsFailureCountBeforeEnteringService() async {
        let suiteName = "CloudSyncPrearmOrderingTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set(true, forKey: PingScopeCloudSyncPreference.enabledKey)
        let service = GatedActivationService()
        let activation = PingScopeCloudSyncActivationController(
            service: service,
            defaultsSuiteName: suiteName,
            maximumAutomaticStartFailures: 3
        )

        let automatic = Task { await activation.activatePersisted(hosts: []) }
        await service.waitForEnableCall()

        XCTAssertEqual(
            defaults.integer(forKey: PingScopeCloudSyncPreference.automaticStartFailureCountKey),
            1,
            "a hard process death at this point must leave a durable consumed attempt"
        )

        await service.releaseEnable(with: .idle)
        _ = await automatic.value
        XCTAssertEqual(
            defaults.integer(forKey: PingScopeCloudSyncPreference.automaticStartFailureCountKey),
            0
        )
    }

    func testUserDisableSupersedesInFlightAutomaticActivationWithoutRecordingFailure() async {
        let suiteName = "CloudSyncActivationGenerationTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set(true, forKey: PingScopeCloudSyncPreference.enabledKey)
        let service = GatedActivationService()
        let activation = PingScopeCloudSyncActivationController(
            service: service,
            defaultsSuiteName: suiteName
        )

        let automatic = Task { await activation.activatePersisted(hosts: []) }
        await service.waitForEnableCall()
        let disabled = await activation.setEnabledByUser(false, hosts: [])
        await service.releaseEnable(with: .failed("superseded"))
        _ = await automatic.value

        XCTAssertFalse(disabled.isEnabled)
        XCTAssertFalse(defaults.bool(forKey: PingScopeCloudSyncPreference.enabledKey))
        XCTAssertEqual(
            defaults.integer(forKey: PingScopeCloudSyncPreference.automaticStartFailureCountKey),
            0
        )
    }

    func testPurgeWhileParkingFailedActivationWinsOverRetryPreference() async {
        let suite = "PurgeWhileParking.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let service = RecordingActivationService(status: .failed("offline"), purgeOnDisable: suite)
        let controller = PingScopeCloudSyncActivationController(service: service, defaultsSuiteName: suite)
        let state = await controller.setEnabledByUser(true, hosts: [])
        XCTAssertFalse(PingScopeCloudSyncPreference.isEnabled(in: defaults))
        XCTAssertFalse(state.isEnabled)
        XCTAssertFalse(state.statusText.contains("retry"))
    }

    func testManualEnableFailureKeepsPersistedPreferenceAndSkipsAutomaticFailureCount() async {
        let suiteName = "CloudSyncManualEnableTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let service = RecordingActivationService(status: .failed("transient"))
        let activation = PingScopeCloudSyncActivationController(
            service: service,
            defaultsSuiteName: suiteName,
            maximumAutomaticStartFailures: 3
        )

        let state = await activation.setEnabledByUser(true, hosts: [])

        XCTAssertTrue(state.isEnabled, "the toggle must expose the saved opt-in so the user can revoke it")
        XCTAssertTrue(state.statusText.contains("paused"))
        XCTAssertFalse(state.shouldObserveStatus, "Manual opt-in can survive a failed start without a running engine")
        // The user's explicit preference survives a transient failure; only
        // repeated AUTOMATIC startup failures may turn it off.
        XCTAssertTrue(defaults.bool(forKey: PingScopeCloudSyncPreference.enabledKey))
        XCTAssertEqual(
            defaults.integer(forKey: PingScopeCloudSyncPreference.automaticStartFailureCountKey),
            0
        )

        let disabled = await activation.setEnabledByUser(false, hosts: [])
        XCTAssertFalse(disabled.isEnabled)
        let nextLaunchService = RecordingActivationService(status: .idle)
        let nextLaunch = PingScopeCloudSyncActivationController(
            service: nextLaunchService, defaultsSuiteName: suiteName
        )
        let relaunchedState = await nextLaunch.activatePersisted(hosts: [])
        let enableCalls = await nextLaunchService.enableCallCount()
        XCTAssertFalse(relaunchedState.isEnabled)
        XCTAssertEqual(enableCalls, 0, "revoking a paused opt-in must survive the next launch")
    }

    func testRepeatedAutomaticStartFailuresStopFuturePersistedAutoEnable() async {
        let suiteName = "CloudSyncLaunchGuardTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set(true, forKey: PingScopeCloudSyncPreference.enabledKey)
        defaults.set(
            PingScopeCloudSyncActivationController.defaultMaximumAutomaticStartFailures,
            forKey: PingScopeCloudSyncPreference.automaticStartFailureCountKey
        )
        let boundary = ThrowingAvailabilityCloudSyncBoundary()
        let service = PingScopeCloudSyncService(
            historyStore: InMemoryHistoryStore(),
            hostStore: LockedSharedHostStore(state: SharedHostStoreState(hosts: [])),
            boundary: boundary,
            recordBuilder: DefaultCloudSyncRecordBuilder(),
            registrySuiteName: suiteName
        )
        let activation = PingScopeCloudSyncActivationController(
            service: service,
            defaultsSuiteName: suiteName
        )

        let state = await activation.activatePersisted(hosts: [])
        let availabilityCallCount = await boundary.accountAvailabilityCallCount()

        XCTAssertFalse(state.isEnabled)
        XCTAssertFalse(defaults.bool(forKey: PingScopeCloudSyncPreference.enabledKey))
        XCTAssertEqual(availabilityCallCount, 0)
        XCTAssertTrue(state.statusText.contains("repeated startup failures"))
    }

    func testOnlySuccessfulActivationStartsObservingRuntimeStatus() async {
        let suite = "CloudSyncObservationTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        for status in [PingScopeCloudSyncStatus.idle, .syncing] {
            let service = RecordingActivationService(status: status)
            let controller = PingScopeCloudSyncActivationController(service: service, defaultsSuiteName: suite)
            let started = await controller.setEnabledByUser(true, hosts: [])
            XCTAssertTrue(started.shouldObserveStatus)
            XCTAssertEqual(started.statusText, status.settingsText)
            let stopped = await controller.setEnabledByUser(false, hosts: [])
            XCTAssertFalse(stopped.shouldObserveStatus)
        }
    }

    func testSettingsStatusTracksAccountLossRecoveryAndDisableAfterActivation() async throws {
        let boundary = AccountChangingCloudSyncBoundary(availability: .privateAccount)
        let coordinator = PingScopeCloudSyncCoordinator(boundary: boundary)
        await coordinator.setEnabled(true)
        let stream = await coordinator.statusUpdates()
        let result = await TimeoutRace.run(.seconds(2), joinTimeout: .zero) {
            var updates = stream.makeAsyncIterator()
            var text = [String]()
            if let status = await updates.next() { text.append(status.settingsText) }
            await boundary.emitAccountChange(availability: .unavailable)
            if let status = await updates.next() { text.append(status.settingsText) }
            await boundary.emitAccountChange(availability: .privateAccount)
            if let status = await updates.next() { text.append(status.settingsText) }
            await coordinator.setEnabled(false)
            if let status = await updates.next() { text.append(status.settingsText) }
            return text
        }
        guard case let .success(messages) = result else { return XCTFail("Missing iCloud status transition") }
        XCTAssertEqual(messages, ["Sync enabled", "Private iCloud account unavailable", "Sync enabled", "Off"])
    }

    func testSignInAccountChangeRestartsAfterStopAndResumesUpload() async throws {
        let boundary = AccountChangingCloudSyncBoundary(availability: .privateAccount)
        let coordinator = PingScopeCloudSyncCoordinator(boundary: boundary)
        let sample = PingResult.success(hostID: UUID(), latency: .milliseconds(12))

        await coordinator.setEnabled(true)
        await boundary.emitAccountChange(availability: .unavailable)

        let unavailableStatus = await coordinator.status
        let uploadWhileUnavailable = try await coordinator.upload(samples: [sample], hosts: [])
        XCTAssertEqual(unavailableStatus, .accountUnavailable)
        XCTAssertFalse(uploadWhileUnavailable)

        await boundary.emitAccountChange(availability: .privateAccount)

        let recoveredUpload = try await coordinator.upload(samples: [sample], hosts: [])
        XCTAssertTrue(recoveredUpload)
        let recoveredStatus = await coordinator.status
        let stats = await boundary.stats()
        XCTAssertEqual(recoveredStatus, .idle)
        XCTAssertEqual(stats.startCount, 2)
        XCTAssertEqual(stats.stopCount, 2)
        XCTAssertEqual(stats.uploadedRecordCount, 1)
    }

    func testAccountLossRejectsCompletionOfAnInFlightUpload() async throws {
        let boundary = GatedInFlightUploadBoundary()
        let coordinator = PingScopeCloudSyncCoordinator(boundary: boundary)
        let sample = PingResult.success(hostID: UUID(), latency: .milliseconds(12))

        await coordinator.setEnabled(true)
        let upload = Task { () -> CloudSyncUploadConfirmation? in
            try? await coordinator.uploadWithConfirmation(samples: [sample], hosts: [])
        }
        await boundary.waitForUploadStart()

        await boundary.emitAccountChange(availability: .unavailable)
        await boundary.releaseUpload()
        let confirmation = await upload.value
        let status = await coordinator.status

        XCTAssertNil(confirmation)
        XCTAssertEqual(status, .accountUnavailable)
    }

    func testAccountRestartDuringRecordBuildCannotUploadIntoNewLifecycle() async throws {
        let boundary = LifecycleRecordingBoundary()
        let builder = GatedCloudSyncRecordBuilder()
        let coordinator = PingScopeCloudSyncCoordinator(boundary: boundary, recordBuilder: builder)
        let sample = PingResult.success(hostID: UUID(), latency: .milliseconds(12))

        await coordinator.setEnabled(true)
        let upload = Task { () -> Bool in
            (try? await coordinator.upload(samples: [sample], hosts: [])) ?? false
        }
        await builder.waitForSampleBuildStart()

        await boundary.emitAccountChange(availability: .privateAccount)
        await builder.releaseSampleBuild()

        let uploaded = await upload.value
        let uploadCount = await boundary.uploadCount()
        let status = await coordinator.status
        XCTAssertFalse(uploaded)
        XCTAssertEqual(uploadCount, 0)
        XCTAssertEqual(status, .idle)
    }

    func testRedundantEnableDoesNotInvalidateInFlightUpload() async throws {
        let boundary = GatedInFlightUploadBoundary()
        let coordinator = PingScopeCloudSyncCoordinator(boundary: boundary)
        let sample = PingResult.success(hostID: UUID(), latency: .milliseconds(12))

        await coordinator.setEnabled(true)
        let upload = Task { () -> CloudSyncUploadConfirmation? in
            try? await coordinator.uploadWithConfirmation(samples: [sample], hosts: [])
        }
        await boundary.waitForUploadStart()

        await coordinator.setEnabled(true)
        await boundary.releaseUpload()

        let confirmation = await upload.value
        let status = await coordinator.status
        XCTAssertNotNil(confirmation)
        XCTAssertEqual(status, .idle)
    }

    func testRedundantEnableWaitsForOwnedInitialStartup() async throws {
        let boundary = GatedStartupBoundary(gateInitialStart: true)
        let coordinator = PingScopeCloudSyncCoordinator(boundary: boundary)
        let initialEnable = Task { await coordinator.setEnabled(true) }
        await boundary.waitForGatedStart()
        let completion = AsyncCompletionProbe()
        let redundantEnable = Task {
            await coordinator.setEnabled(true)
            await completion.finish()
        }

        try await Task.sleep(for: .milliseconds(25))
        let statusWhileStarting = await coordinator.status
        let completedWhileStarting = await completion.isFinished()
        XCTAssertEqual(statusWhileStarting, .checkingAccount)
        XCTAssertFalse(completedWhileStarting)

        await boundary.releaseStart()
        await initialEnable.value
        await redundantEnable.value

        let status = await coordinator.status
        let startCount = await boundary.startCount()
        let running = await boundary.isRunning()
        XCTAssertEqual(startCount, 1)
        XCTAssertTrue(running)
        XCTAssertEqual(status, .idle)
    }

    func testRedundantEnableWaitsForOwnedRecovery() async throws {
        let boundary = GatedStartupBoundary(gateInitialStart: false)
        let recoveryGate = RecoveryCallbackGate()
        let coordinator = PingScopeCloudSyncCoordinator(boundary: boundary)
        await coordinator.setAccountChangeHandler {
            await recoveryGate.waitForRelease()
        }
        await coordinator.setEnabled(true)

        let accountChange = Task {
            await boundary.emitAccountChange()
        }
        await recoveryGate.waitUntilStarted()
        let completion = AsyncCompletionProbe()
        let redundantEnable = Task {
            await coordinator.setEnabled(true)
            await completion.finish()
        }

        try await Task.sleep(for: .milliseconds(25))
        let statusWhileRecovering = await coordinator.status
        let completedWhileRecovering = await completion.isFinished()
        XCTAssertEqual(statusWhileRecovering, .idle)
        XCTAssertFalse(completedWhileRecovering)

        await recoveryGate.release()
        await accountChange.value
        await redundantEnable.value

        let status = await coordinator.status
        let startCount = await boundary.startCount()
        let running = await boundary.isRunning()
        XCTAssertEqual(startCount, 2)
        XCTAssertTrue(running)
        XCTAssertEqual(status, .idle)
    }

    func testJoinedEnableWaitsForSupersedingAccountRecovery() async throws {
        let boundary = GatedAvailabilityBoundary()
        let coordinator = PingScopeCloudSyncCoordinator(boundary: boundary)
        let initialCompletion = AsyncCompletionProbe()
        let initialEnable = Task {
            await coordinator.setEnabled(true)
            await initialCompletion.finish()
        }
        await boundary.waitUntilFirstAvailabilityStarted()
        let joinedWaiter = AsyncCompletionProbe()
        await coordinator.setJoinedEnableWaitObserverForTesting { Task { await joinedWaiter.finish() } }
        let completion = AsyncCompletionProbe()
        let joinedEnable = Task {
            await coordinator.setEnabled(true)
            await completion.finish()
        }
        let joinDeadline = ContinuousClock.now.advanced(by: .seconds(1))
        while await joinedWaiter.isFinished() == false, ContinuousClock.now < joinDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        let didJoin = await joinedWaiter.isFinished()
        XCTAssertTrue(didJoin, "the redundant caller must enter the join branch before the account change")

        let accountChange = Task {
            await boundary.emitAccountChange()
        }
        await boundary.waitUntilGatedStart()
        try await Task.sleep(for: .milliseconds(25))

        let initialCompletedWhileRecoveryBlocked = await initialCompletion.isFinished()
        XCTAssertFalse(
            initialCompletedWhileRecoveryBlocked,
            "the original enable must wait for the recovery that superseded it"
        )
        let completedWhileRecoveryBlocked = await completion.isFinished()
        XCTAssertFalse(
            completedWhileRecoveryBlocked,
            "a joined enable must wait for the recovery that superseded the cancelled enable"
        )

        await boundary.releaseGatedStart()
        await accountChange.value
        await initialEnable.value
        await joinedEnable.value
        let status = await coordinator.status
        XCTAssertEqual(status, .idle)
        let initialCompleted = await initialCompletion.isFinished()
        XCTAssertTrue(initialCompleted)
        let completed = await completion.isFinished()
        XCTAssertTrue(completed)
    }

    func testSupersededServiceDisableCannotStopNewerEnable() async throws {
        let historyStore = InMemoryHistoryStore()
        let boundary = GatedLifecycleBoundary()
        let hostStore = LockedSharedHostStore(state: SharedHostStoreState(hosts: []))
        let suiteName = "CloudSyncSupersededToggleTests-\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }
        let service = PingScopeCloudSyncService(
            historyStore: historyStore,
            hostStore: hostStore,
            boundary: boundary,
            recordBuilder: DefaultCloudSyncRecordBuilder(),
            registrySuiteName: suiteName
        )

        await service.setEnabled(true, hosts: [])
        await boundary.suspendHandlerClear()
        await boundary.suspendStops()

        let disabling = Task { await service.setEnabled(false, hosts: []) }
        try await waitUntil { await boundary.handlerClearHasStarted() }
        let enabling = Task { await service.setEnabled(true, hosts: []) }

        await boundary.releaseHandlerClear()
        try await waitUntil { await boundary.stopHasStarted() }
        await boundary.releaseStops()
        await disabling.value
        await enabling.value

        let status = await service.status()
        let running = await boundary.isRunning()
        XCTAssertEqual(status, .idle)
        XCTAssertTrue(running)
    }

    func testCapturedAccountChangeDuringDisableCannotRestartAfterOptOut() async throws {
        let historyStore = InMemoryHistoryStore()
        let boundary = AccountChangingCloudSyncBoundary(availability: .privateAccount)
        let hostStore = LockedSharedHostStore(state: SharedHostStoreState(hosts: []))
        let gate = DisableTeardownGate()
        let suiteName = "CloudSyncCrossedDisableTests-\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }
        let service = PingScopeCloudSyncService(
            historyStore: historyStore,
            hostStore: hostStore,
            boundary: boundary,
            recordBuilder: DefaultCloudSyncRecordBuilder(),
            registrySuiteName: suiteName,
            beforeDisableCoordinatorTeardown: {
                await gate.waitForRelease()
            }
        )

        await service.setEnabled(true, hosts: [])
        let disabling = Task { await service.setEnabled(false, hosts: []) }
        await gate.waitUntilStarted()

        await boundary.emitAccountChange(availability: .privateAccount)
        await gate.release()
        await disabling.value

        let status = await service.status()
        let stats = await boundary.stats()
        XCTAssertEqual(status, .off)
        XCTAssertEqual(stats.startCount, 1)
        XCTAssertEqual(stats.stopCount, 1)
    }

    func testSupersededDisablePreservesNewerEnableRecoveryHandler() async throws {
        let history = OutboxHistoryStore()
        let boundary = AccountChangingCloudSyncBoundary(availability: .privateAccount)
        let gate = DeferredCancellationGate()
        let suite = "CloudSyncSupersededDisableRecovery.\(UUID().uuidString)"
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let service = PingScopeCloudSyncService(
            historyStore: history,
            hostStore: LockedSharedHostStore(state: SharedHostStoreState(hosts: [])),
            boundary: boundary,
            recordBuilder: DefaultCloudSyncRecordBuilder(),
            registrySuiteName: suite,
            beforeDisableCoordinatorTeardown: { await gate.run() }
        )
        addTeardownBlock {
            await gate.release()
            let stopped = await TimeoutRace.run(.seconds(3)) {
                await service.setEnabled(false, hosts: [])
                return true
            }
            guard case .success(true) = stopped else { return XCTFail("service cleanup must finish") }
        }
        await service.setEnabled(true, hosts: [])
        let disabling = Task { await service.setEnabled(false, hosts: []) }
        defer { disabling.cancel() }
        try await waitUntil { await gate.hasStarted() }
        guard await gate.hasStarted() else { return }

        // The new enable installs its recovery callback before the old
        // disable resumes its coordinator teardown.
        await service.setEnabled(true, hosts: [])
        await gate.release()
        let disabled = await TimeoutRace.run(.seconds(3)) {
            await disabling.value
            return true
        }
        guard case .success(true) = disabled else { return XCTFail("the superseded disable must finish") }

        await boundary.emitAccountChange(availability: .unavailable)
        let unavailable = await service.status()
        XCTAssertEqual(unavailable, .accountUnavailable)
        let sample = PingResult.success(hostID: UUID(), latency: .milliseconds(8))
        try await history.appendAndWait([sample])
        let recovered = await TimeoutRace.run(.seconds(3)) {
            await boundary.emitAccountChange(availability: .privateAccount)
            return true
        }
        guard case .success(true) = recovered else { return XCTFail("account recovery must finish") }
        let status = await service.status()
        let pending = await history.unsyncedIDs()
        let stats = await boundary.stats()
        XCTAssertEqual(status, .idle)
        XCTAssertEqual(pending, [], "the current recovery callback must resume the service's durable outbox")
        XCTAssertEqual(stats.uploadedRecordCount, 1)
    }

    func testAuthorizationTeardownDoesNotFailOpenBeforeCoordinatorDisable() async throws {
        let historyStore = InMemoryHistoryStore()
        let boundary = AccountChangingCloudSyncBoundary(availability: .privateAccount)
        let hostStore = LockedSharedHostStore(state: SharedHostStoreState(hosts: []))
        let gate = DisableTeardownGate()
        let suiteName = "CloudSyncAuthorizationTeardownTests-\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }
        let service = PingScopeCloudSyncService(
            historyStore: historyStore,
            hostStore: hostStore,
            boundary: boundary,
            recordBuilder: DefaultCloudSyncRecordBuilder(),
            registrySuiteName: suiteName,
            afterDisableAuthorizationTeardown: {
                await gate.waitForRelease()
            }
        )

        await service.setEnabled(true, hosts: [])
        let disabling = Task { await service.setEnabled(false, hosts: []) }
        await gate.waitUntilStarted()

        await boundary.emitAccountChange(availability: .privateAccount)
        await gate.release()
        await disabling.value

        let status = await service.status()
        let stats = await boundary.stats()
        XCTAssertEqual(status, .off)
        XCTAssertEqual(stats.startCount, 1)
        XCTAssertEqual(stats.stopCount, 1)
    }

    func testClearingBoundaryStopChainsBehindInFlightNonClearingRecoveryStop() async throws {
        let boundary = ChainedStopRecordingBoundary()
        let coordinator = PingScopeCloudSyncCoordinator(boundary: boundary)
        await coordinator.setEnabled(true)

        let accountChange = Task { await boundary.emitAccountChange() }
        try await waitUntil { await boundary.stopHasStarted() }
        let disabling = Task { await coordinator.setEnabled(false) }
        try await Task.sleep(for: .milliseconds(25))
        let clearedBeforeRelease = await boundary.hasClearedAccountChangeHandler()
        XCTAssertFalse(
            clearedBeforeRelease,
            "disable must not clear the handler while the recovery stop is still in flight"
        )

        await boundary.releaseStop()
        await disabling.value
        await accountChange.value

        let clearedAfterRelease = await boundary.hasClearedAccountChangeHandler()
        let clearedAfterStopReturned = await boundary.clearedAfterStopReturned()
        let status = await coordinator.status
        XCTAssertTrue(clearedAfterRelease)
        XCTAssertTrue(
            clearedAfterStopReturned,
            "the chained clearing stop must wait for the in-flight stop before clearing"
        )
        XCTAssertEqual(status, .off)
    }

    func testDisableDuringAccountRecoveryCallbackRemainsOff() async {
        let boundary = LifecycleRecordingBoundary()
        let recoveryGate = RecoveryCallbackGate()
        let coordinator = PingScopeCloudSyncCoordinator(boundary: boundary)
        await coordinator.setAccountChangeHandler {
            await recoveryGate.waitForRelease()
        }
        await coordinator.setEnabled(true)

        let accountChange = Task {
            await boundary.emitAccountChange(availability: .privateAccount)
        }
        await recoveryGate.waitUntilStarted()
        let disabling = Task { await coordinator.setEnabled(false) }
        await disabling.value
        await recoveryGate.release()
        await accountChange.value

        let status = await coordinator.status
        XCTAssertEqual(status, .off)
    }

    func testRecordBuilderErrorRestoresIdleStatus() async {
        let boundary = LifecycleRecordingBoundary()
        let coordinator = PingScopeCloudSyncCoordinator(
            boundary: boundary,
            recordBuilder: ThrowingHostRecordBuilder()
        )
        let host = HostConfig(displayName: "Host", address: "host.example")
        await coordinator.setEnabled(true)

        do {
            _ = try await coordinator.upload(
                samples: [],
                hosts: [CloudSyncHostVersion(config: host, modifiedAt: .now)]
            )
            XCTFail("Expected record construction to fail")
        } catch {}

        let status = await coordinator.status
        XCTAssertEqual(status, .idle)
    }

    func testBoundaryUploadErrorRestoresIdleStatus() async {
        let boundary = ThrowingUploadBoundary()
        let coordinator = PingScopeCloudSyncCoordinator(boundary: boundary)
        let sample = PingResult.success(hostID: UUID(), latency: .milliseconds(12))
        await coordinator.setEnabled(true)

        do {
            _ = try await coordinator.upload(samples: [sample], hosts: [])
            XCTFail("Expected upload to fail")
        } catch {}

        let status = await coordinator.status
        XCTAssertEqual(status, .idle)
    }

    func testAccountChangePolicyContinuesForSignInAndStopsForAccountLoss() {
        let previousUser = CKRecord.ID(recordName: "previous-user")
        let currentUser = CKRecord.ID(recordName: "current-user")
        XCTAssertEqual(
            PingScopeCKSyncAccountChangePolicy.disposition(for: .signIn(currentUser: currentUser)),
            .continueSync
        )
        XCTAssertEqual(
            PingScopeCKSyncAccountChangePolicy.disposition(for: .signOut(previousUser: previousUser)),
            .stopSync
        )
        XCTAssertEqual(
            PingScopeCKSyncAccountChangePolicy.disposition(
                for: .switchAccounts(previousUser: previousUser, currentUser: currentUser)
            ),
            .stopSync
        )
    }

    func testAccountChangeCancellationEscapesCloudKitDelegateTaskContext() async throws {
        let contextProbe = CloudKitDelegateTaskContextProbe()
        let fixture = makeRealBoundaryFixture(
            cancelSyncEngine: { _ in
                await contextProbe.record(
                    inheritedDelegateContext: CloudKitDelegateTaskContext.isActive
                )
            }
        )
        let coordinator = PingScopeCloudSyncCoordinator(boundary: fixture.boundary)
        await coordinator.setEnabled(true)
        fixture.host.setAvailability(.unavailable)
        let latestDelegate = await fixture.host.latestDelegate()
        let delegate = try XCTUnwrap(latestDelegate)

        await CloudKitDelegateTaskContext.$isActive.withValue(true) {
            await delegate.handleEvent(
                cloudKitAccountChangeEvent(
                    .signOut(previousUser: CKRecord.ID(recordName: "signed-out-user"))
                ),
                syncEngine: inertCloudKitSyncEngineArgument()
            )
        }
        try await waitUntil { await contextProbe.invocationCount() == 1 }

        let inheritedContexts = await contextProbe.inheritedContexts()
        XCTAssertEqual(inheritedContexts, [false])
    }

    func testAccountChangeRecoveryEscapesCloudKitDelegateTaskContext() async throws {
        let contextProbe = CloudKitDelegateTaskContextProbe()
        let fixture = makeRealBoundaryFixture(cancelSyncEngine: { _ in })
        await fixture.boundary.setAccountChangeHandler {
            await contextProbe.record(
                inheritedDelegateContext: CloudKitDelegateTaskContext.isActive
            )
        }
        _ = try await fixture.boundary.accountAvailability()
        try await fixture.boundary.start()
        let latestDelegate = await fixture.host.latestDelegate()
        let delegate = try XCTUnwrap(latestDelegate)

        await CloudKitDelegateTaskContext.$isActive.withValue(true) {
            await delegate.handleEvent(
                cloudKitAccountChangeEvent(
                    .signOut(previousUser: CKRecord.ID(recordName: "signed-out-user"))
                ),
                syncEngine: inertCloudKitSyncEngineArgument()
            )
        }
        try await waitUntil { await contextProbe.invocationCount() == 1 }

        let inheritedContexts = await contextProbe.inheritedContexts()
        XCTAssertEqual(inheritedContexts, [false])
        await fixture.boundary.stop()
    }

    func testCloudSyncPreferenceDefaultsOff() {
        let suiteName = "CloudSyncPreferenceTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        XCTAssertFalse(PingScopeCloudSyncPreference.isEnabled(in: defaults))
    }

    func testToggleOffNeverStartsEngineOrCreatesOrUploadsRecordsAndStopsFurtherActivity() async throws {
        let boundary = FakeCloudSyncBoundary(availability: .privateAccount)
        let builder = CountingCloudSyncRecordBuilder()
        let coordinator = PingScopeCloudSyncCoordinator(boundary: boundary, recordBuilder: builder)
        let host = HostConfig(displayName: "HTTPS", address: "example.com", method: .https, port: 443)
        let sample = PingResult.success(hostID: host.id, latency: .milliseconds(20))

        await coordinator.setEnabled(false)
        _ = try await coordinator.upload(samples: [sample], hosts: [CloudSyncHostVersion(config: host, modifiedAt: .now)])

        var stats = await boundary.stats()
        var recordCount = await builder.count()
        XCTAssertEqual(stats.startCount, 0)
        XCTAssertEqual(recordCount, 0)
        XCTAssertEqual(stats.uploadedRecordCount, 0)

        await coordinator.setEnabled(true)
        _ = try await coordinator.upload(samples: [sample], hosts: [CloudSyncHostVersion(config: host, modifiedAt: .now)])
        stats = await boundary.stats()
        recordCount = await builder.count()
        XCTAssertEqual(stats.startCount, 1)
        XCTAssertEqual(recordCount, 2)
        XCTAssertEqual(stats.uploadedRecordCount, 2)

        await coordinator.setEnabled(false)
        _ = try await coordinator.upload(samples: [sample], hosts: [CloudSyncHostVersion(config: host, modifiedAt: .now)])
        stats = await boundary.stats()
        recordCount = await builder.count()
        XCTAssertEqual(stats.stopCount, 2)
        XCTAssertEqual(recordCount, 2)
        XCTAssertEqual(stats.uploadedRecordCount, 2)
    }

    func testDisablingStopsWithoutUploadingOrDeletingSharedSubscription() async {
        let boundary = FakeCloudSyncBoundary(availability: .privateAccount)
        let builder = CountingCloudSyncRecordBuilder()
        let coordinator = PingScopeCloudSyncCoordinator(boundary: boundary, recordBuilder: builder)

        await coordinator.setEnabled(true)
        await coordinator.setEnabled(false)

        let stats = await boundary.stats()
        let recordCount = await builder.count()
        let status = await coordinator.status
        XCTAssertEqual(stats.startCount, 1)
        XCTAssertEqual(stats.stopCount, 1)
        XCTAssertEqual(stats.uploadedRecordCount, 0)
        XCTAssertEqual(recordCount, 0)
        XCTAssertEqual(status, .off)
    }

    func testRepeatedDisableCallsStopWithoutStartingOrUploading() async {
        let boundary = FakeCloudSyncBoundary(availability: .privateAccount)
        let coordinator = PingScopeCloudSyncCoordinator(boundary: boundary)

        await coordinator.setEnabled(false)
        await coordinator.setEnabled(false)

        let stats = await boundary.stats()
        let status = await coordinator.status
        XCTAssertEqual(stats.stopCount, 2)
        XCTAssertEqual(stats.startCount, 0)
        XCTAssertEqual(stats.uploadedRecordCount, 0)
        XCTAssertEqual(status, .off)
    }

    func testRealBoundaryNeverEnabledStopDoesNotConstructCloudKitResourcesOrTouchHost() async throws {
        // This default production boundary would SIGTRAP under SwiftPM if stop
        // accidentally constructed its CKContainer.
        let productionBoundary = CKSyncEngineBoundary(
            stateKey: "CloudSyncBoundaryTests-\(UUID().uuidString)"
        )
        await productionBoundary.stop()

        let fixture = makeRealBoundaryFixture()

        await fixture.boundary.stop()

        let events = await fixture.host.events()
        XCTAssertEqual(events, [])
    }

    func testStartupApplyFailureDuringSendCannotReportSuccessfulActivation() async throws {
        let fixture = makeRealBoundaryFixture(onRemoteChanges: { _, _ in
            throw CloudSyncBoundaryError.remoteApplyFailed
        })
        fixture.host.setSendHook { delegate in
            await delegate.applyRemoteChanges(records: [], deletions: [])
            await delegate.setActive(false)
        }
        let coordinator = PingScopeCloudSyncCoordinator(boundary: fixture.boundary)

        await coordinator.setEnabled(true)

        let status = await coordinator.status
        XCTAssertEqual(status, .failed("remoteApplyFailed"))
        let activeHandles = await fixture.host.activeHandleCount()
        XCTAssertEqual(activeHandles, 0)
        await coordinator.setEnabled(false)
    }

    func testInactiveDelegateDuringStartupSendReportsFailedActivation() async throws {
        let fixture = makeRealBoundaryFixture()
        fixture.host.setSendHook { delegate in
            // Exercise the inactive branch independently of the preceding
            // apply-failure read. Native event timing is not driven here.
            await delegate.setActive(false)
        }
        let coordinator = PingScopeCloudSyncCoordinator(boundary: fixture.boundary)
        let stateKey = fixture.stateKey
        addTeardownBlock {
            let stopped = await TimeoutRace.run(.seconds(3)) { await coordinator.setEnabled(false) }
            guard case .success = stopped else { return XCTFail("coordinator cleanup must finish") }
            PingScopeCKSyncEngineDelegate.clearPersistedState(for: stateKey)
            UserDefaults.standard.removeObject(forKey: stateKey + ".SubscriptionMayExist")
        }

        let activated = await TimeoutRace.run(.seconds(3)) { await coordinator.setEnabled(true) }
        guard case .success = activated else { return XCTFail("aborted startup must finish") }

        let status = await coordinator.status
        let activeHandles = await fixture.host.activeHandleCount()
        let events = await fixture.host.events()
        XCTAssertEqual(status, .failed("inactive"), "an aborted startup must not report idle without an engine")
        XCTAssertEqual(activeHandles, 0)
        XCTAssertFalse(events.contains(.fetchChanges))
        XCTAssertEqual(events.filter { $0 == .cancel }.count, 1)
        XCTAssertEqual(events.filter { $0 == .release }.count, 1)
    }

    func testRelaunchedStopAfterFailedEngineConstructionRetainsSharedSubscription() async throws {
        let stateKey = "CloudSyncSubscriptionOwnership.\(UUID().uuidString)"
        defer {
            PingScopeCKSyncEngineDelegate.clearPersistedState(for: stateKey)
            UserDefaults.standard.removeObject(forKey: stateKey + ".SubscriptionMayExist")
        }
        let previous = makeRealBoundaryFixture(stateKey: stateKey)
        try await previous.boundary.start()

        // Model a process exit without stop(), followed by a launch whose
        // engine cannot be constructed even after discarding serialization.
        let relaunched = makeRealBoundaryFixture(stateKey: stateKey)
        relaunched.host.failEngineConstruction(times: 2)
        do {
            try await relaunched.boundary.start()
            XCTFail("expected both construction attempts to fail")
        } catch {}
        await relaunched.boundary.stop()

        await assertBoundaryIsInactive(relaunched.boundary)
        let activeHandles = await relaunched.host.activeHandleCount()
        XCTAssertEqual(activeHandles, 0)
        let repeatedStop = makeRealBoundaryFixture(stateKey: stateKey)
        await repeatedStop.boundary.stop()
        let events = await repeatedStop.host.events()
        XCTAssertEqual(events, [], "stopping again must not initialize resources or delete shared subscriptions")
        await previous.boundary.stop()
    }

    func testLegacySerializedStateDoesNotAuthorizeDeletingSharedSubscription() async {
        let stateKey = "CloudSyncLegacySubscription.\(UUID().uuidString)"
        defer {
            PingScopeCKSyncEngineDelegate.clearPersistedState(for: stateKey)
            UserDefaults.standard.removeObject(forKey: stateKey + ".SubscriptionMayExist")
        }
        UserDefaults.standard.set(Data("previous engine state".utf8), forKey: stateKey)
        let fixture = makeRealBoundaryFixture(stateKey: stateKey)

        await fixture.boundary.stop()

        let events = await fixture.host.events()
        XCTAssertEqual(events, [], "a checkpoint does not authorize deleting a shared subscription")
        XCTAssertEqual(UserDefaults.standard.data(forKey: stateKey), Data("previous engine state".utf8))
    }

    func testStopIgnoresLegacyOwnershipMarkerWhenResourcesUnavailable() async {
        let stateKey = "CloudSyncOwnedSubscriptionUnavailable.\(UUID().uuidString)"
        let ownershipKey = stateKey + ".SubscriptionMayExist"
        defer { UserDefaults.standard.removeObject(forKey: ownershipKey) }
        UserDefaults.standard.set(true, forKey: ownershipKey)
        let host = LiveCloudKitEngineHost(
            containerIdentifier: "iCloud.test.unentitled",
            containerProvider: DefaultCloudKitContainerProvider(entitledContainerIdentifiers: { [] })
        )
        let boundary = CKSyncEngineBoundary(
            engineHost: host, stateKey: stateKey,
            subscriptionID: "CloudSyncOwnedSubscriptionUnavailable"
        )

        await boundary.stop()

        XCTAssertTrue(
            UserDefaults.standard.bool(forKey: ownershipKey),
            "a live host without resources did not confirm deletion"
        )
    }

    func testAccountAvailabilityChangesPreserveFailedApplyCheckpointUntilReplay() async throws {
        let stateKey = "CloudSyncAccountAvailabilityReplay-\(UUID().uuidString)"
        let attempts = LockedCounter()
        let deletion = CloudSyncRemoteDeletion(
            recordID: CKRecord.ID(recordName: UUID().uuidString, zoneID: PingScopeCloudKitModel.zoneID),
            recordType: PingScopeCloudKitModel.RecordType.pingSample
        )
        let fixture = makeRealBoundaryFixture(stateKey: stateKey, onRemoteChanges: { _, deletions in
            XCTAssertEqual(deletions, [deletion])
            attempts.increment()
            if attempts.value() == 1 { throw CloudSyncBoundaryError.remoteApplyFailed }
        })
        let coordinator = PingScopeCloudSyncCoordinator(boundary: fixture.boundary)
        addTeardownBlock {
            let stopped = await TimeoutRace.run(.seconds(3)) { await coordinator.setEnabled(false) }
            guard case .success = stopped else { return XCTFail("coordinator cleanup must finish") }
            PingScopeCKSyncEngineDelegate.clearPersistedState(for: stateKey)
            UserDefaults.standard.removeObject(forKey: stateKey + ".SubscriptionMayExist")
        }
        let checkpoint = Data("token before the failed deletion".utf8)
        let advanced = Data("token after the failed deletion".utf8)
        UserDefaults.standard.set(checkpoint, forKey: stateKey)
        fixture.host.setFetchHook { delegate in
            XCTAssertEqual(delegate.restoredStateData(), checkpoint)
            await delegate.handleFetchCheckpointEvent(.willFetchChanges)
            UserDefaults.standard.set(advanced, forKey: stateKey)
            await delegate.handleFetchedRecordZoneChanges(records: [], deletions: [deletion], cancelOperations: {})
            await delegate.handleFetchCheckpointEvent(.didFetchChanges)
        }
        await coordinator.setEnabled(true)
        let failedStatus = await coordinator.status
        XCTAssertEqual(failedStatus, .failed("remoteApplyFailed"))
        XCTAssertTrue(UserDefaults.standard.bool(forKey: stateKey + ".RequiresReplay"))
        XCTAssertEqual(UserDefaults.standard.data(forKey: stateKey + ".FetchCheckpoint"), checkpoint)

        // The observer reports availability, not an account-identity transition.
        // Temporary unavailability and return must retain the failed batch's token.
        await fixture.host.emitAccountChange(availability: .unavailable)
        let unavailableStatus = await coordinator.status
        XCTAssertEqual(unavailableStatus, .accountUnavailable)
        XCTAssertTrue(UserDefaults.standard.bool(forKey: stateKey + ".RequiresReplay"))
        XCTAssertEqual(UserDefaults.standard.data(forKey: stateKey + ".FetchCheckpoint"), checkpoint)

        await fixture.host.emitAccountChange(availability: .privateAccount)

        let recoveredStatus = await coordinator.status
        let creationCount = await fixture.host.engineCreationCount()
        XCTAssertEqual(recoveredStatus, .idle)
        XCTAssertEqual(attempts.value(), 2, "the replacement must receive the deletion again")
        XCTAssertEqual(creationCount, 2)
        XCTAssertFalse(UserDefaults.standard.bool(forKey: stateKey + ".RequiresReplay"))
        XCTAssertNil(UserDefaults.standard.data(forKey: stateKey + ".FetchCheckpoint"))
        XCTAssertEqual(UserDefaults.standard.data(forKey: stateKey), advanced)
    }

    func testRetiredDelegateTypedAccountLossCannotClearReplacementCheckpoint() async throws {
        let changes: [CKSyncEngine.Event.AccountChange.ChangeType] = [
            .signOut(previousUser: CKRecord.ID(recordName: "previous-user")),
            .switchAccounts(
                previousUser: CKRecord.ID(recordName: "previous-user"),
                currentUser: CKRecord.ID(recordName: "current-user")
            )
        ]
        for change in changes {
            let stateKey = "CloudSyncRetiredAccountCallback-\(UUID().uuidString)"
            let fixture = makeRealBoundaryFixture(stateKey: stateKey)
            let boundary = fixture.boundary
            let coordinator = PingScopeCloudSyncCoordinator(boundary: boundary)
            addTeardownBlock {
                let stopped = await TimeoutRace.run(.seconds(3)) { await coordinator.setEnabled(false) }
                guard case .success = stopped else { return XCTFail("coordinator cleanup must finish") }
                PingScopeCKSyncEngineDelegate.clearPersistedState(for: stateKey)
                UserDefaults.standard.removeObject(forKey: stateKey + ".SubscriptionMayExist")
            }
            await coordinator.setEnabled(true)
            let originalDelegate = await fixture.host.latestDelegate()
            let original = try XCTUnwrap(originalDelegate)
            await coordinator.setEnabled(false)
            await coordinator.setEnabled(true)
            let replacementDelegate = await fixture.host.latestDelegate()
            let replacement = try XCTUnwrap(replacementDelegate)
            XCTAssertFalse(original === replacement)
            let checkpoint = Data("replacement pre-fetch checkpoint".utf8)
            let advanced = Data("replacement advanced state".utf8)
            UserDefaults.standard.set(checkpoint, forKey: stateKey)
            replacement.beginFetchCheckpoint()
            UserDefaults.standard.set(advanced, forKey: stateKey)

            // Model A's detached callback arriving after stop and startup B.
            // Invoke the production handler; native task scheduling is not driven here.
            let delivered = await TimeoutRace.run(.seconds(3)) {
                await boundary.handleAccountChange(from: original, changeType: change)
            }
            guard case .success = delivered else {
                return XCTFail("retired account callback must finish")
            }

            let activeDelegate = await fixture.host.latestDelegate()
            let creations = await fixture.host.engineCreationCount()
            let releases = await fixture.host.releaseCount()
            let status = await coordinator.status
            XCTAssertTrue(activeDelegate === replacement, "a retired callback must not replace the current engine")
            XCTAssertEqual(creations, 2, "a retired callback must not revalidate or restart current sync")
            XCTAssertEqual(releases, 1)
            XCTAssertEqual(status, .idle)
            XCTAssertEqual(UserDefaults.standard.data(forKey: stateKey), advanced)
            XCTAssertTrue(UserDefaults.standard.bool(forKey: stateKey + ".RequiresReplay"))
            XCTAssertEqual(UserDefaults.standard.data(forKey: stateKey + ".FetchCheckpoint"), checkpoint)
        }
    }

    func testCurrentDelegateTypedAccountLossClearsCheckpointAndRecovers() async throws {
        let changes: [CKSyncEngine.Event.AccountChange.ChangeType] = [
            .signOut(previousUser: CKRecord.ID(recordName: "previous-user")),
            .switchAccounts(
                previousUser: CKRecord.ID(recordName: "previous-user"),
                currentUser: CKRecord.ID(recordName: "current-user")
            )
        ]
        for change in changes {
            let stateKey = "CloudSyncCurrentAccountCallback-\(UUID().uuidString)"
            let fixture = makeRealBoundaryFixture(stateKey: stateKey)
            let boundary = fixture.boundary
            let coordinator = PingScopeCloudSyncCoordinator(boundary: boundary)
            addTeardownBlock {
                let stopped = await TimeoutRace.run(.seconds(3)) { await coordinator.setEnabled(false) }
                guard case .success = stopped else { return XCTFail("coordinator cleanup must finish") }
                PingScopeCKSyncEngineDelegate.clearPersistedState(for: stateKey)
                UserDefaults.standard.removeObject(forKey: stateKey + ".SubscriptionMayExist")
            }
            await coordinator.setEnabled(true)
            let latestDelegate = await fixture.host.latestDelegate()
            let current = try XCTUnwrap(latestDelegate)
            UserDefaults.standard.set(Data("current account checkpoint".utf8), forKey: stateKey)
            current.beginFetchCheckpoint()

            let delivered = await TimeoutRace.run(.seconds(3)) {
                await boundary.handleAccountChange(from: current, changeType: change)
            }
            guard case .success = delivered else {
                return XCTFail("current account callback must finish")
            }

            let activeDelegate = await fixture.host.latestDelegate()
            let creations = await fixture.host.engineCreationCount()
            let releases = await fixture.host.releaseCount()
            let status = await coordinator.status
            XCTAssertNotNil(activeDelegate)
            XCTAssertFalse(activeDelegate === current, "current account loss must retire the owning engine")
            XCTAssertEqual(creations, 2)
            XCTAssertEqual(releases, 1)
            XCTAssertEqual(status, .idle)
            XCTAssertNil(UserDefaults.standard.data(forKey: stateKey))
            XCTAssertFalse(UserDefaults.standard.bool(forKey: stateKey + ".RequiresReplay"))
            XCTAssertNil(UserDefaults.standard.data(forKey: stateKey + ".FetchCheckpoint"))
        }
    }

    func testAccountSwitchRetiresEngineAndClearsStaleSerializedStateBeforeRestart() async throws {
        let stateKey = "CloudSyncAccountSwitchTests-\(UUID().uuidString)"
        defer { UserDefaults.standard.removeObject(forKey: stateKey) }
        let fixture = makeRealBoundaryFixture(stateKey: stateKey, cancelSyncEngine: { _ in })
        let coordinator = PingScopeCloudSyncCoordinator(boundary: fixture.boundary)

        await coordinator.setEnabled(true)
        UserDefaults.standard.set(Data([0x01, 0x02, 0x03]), forKey: stateKey)
        let latestDelegate = await fixture.host.latestDelegate()
        let delegate = try XCTUnwrap(latestDelegate)
        delegate.beginFetchCheckpoint()
        await delegate.handleEvent(
            cloudKitAccountChangeEvent(.switchAccounts(
                previousUser: CKRecord.ID(recordName: "previous-user"),
                currentUser: CKRecord.ID(recordName: "current-user")
            )),
            syncEngine: inertCloudKitSyncEngineArgument()
        )
        try await waitUntil {
            let status = await coordinator.status
            let creations = await fixture.host.engineCreationCount()
            return status == .idle && creations == 2
        }

        let events = await fixture.host.events()
        let statePresenceAtEngineCreation = await fixture.host.statePresenceAtEngineCreation()
        let activeHandleCount = await fixture.host.activeHandleCount()
        XCTAssertEqual(events.filter { if case .createEngine = $0 { true } else { false } }.count, 2)
        XCTAssertEqual(events.filter { $0 == .release }.count, 1)
        XCTAssertEqual(statePresenceAtEngineCreation, [false, false])
        XCTAssertEqual(activeHandleCount, 1)
        XCTAssertNil(UserDefaults.standard.data(forKey: stateKey))
        XCTAssertFalse(UserDefaults.standard.bool(forKey: stateKey + ".RequiresReplay"))
        XCTAssertNil(UserDefaults.standard.data(forKey: stateKey + ".FetchCheckpoint"))
        await coordinator.setEnabled(false)
    }

    func testAccountLossReleasesRetiredEngineDelegate() async {
        let fixture = makeRealBoundaryFixture()
        let coordinator = PingScopeCloudSyncCoordinator(boundary: fixture.boundary)
        await coordinator.setEnabled(true)

        var strongDelegate = await fixture.host.latestDelegate()
        let weakDelegate = WeakCloudSyncDelegateReference(strongDelegate)
        XCTAssertNotNil(weakDelegate.value)
        strongDelegate = nil

        await fixture.host.emitAccountChange(availability: .unavailable)

        let status = await coordinator.status
        let activeHandleCount = await fixture.host.activeHandleCount()
        XCTAssertEqual(status, .accountUnavailable)
        XCTAssertEqual(activeHandleCount, 0)
        XCTAssertNil(weakDelegate.value)
    }

    func testRealBoundaryCoalescesConsecutiveAccountChangesDuringSuspendedRecovery() async {
        let fixture = makeRealBoundaryFixture()
        let recoveryGate = ConsecutiveAccountRecoveryGate()
        await fixture.boundary.setAccountChangeHandler {
            await recoveryGate.handleRecovery()
        }

        let firstChange = Task {
            await fixture.host.emitAccountChange(availability: .unavailable)
        }
        await recoveryGate.waitUntilFirstRecoveryStarted()

        let secondChange = Task {
            await fixture.host.emitAccountChange(availability: .privateAccount)
        }
        await secondChange.value
        await recoveryGate.releaseFirstRecovery()
        await firstChange.value

        let recoveryCount = await recoveryGate.recoveryCount()
        XCTAssertEqual(recoveryCount, 2)
    }

    func testInactiveDelegateSignInEventBehaviorallyRestartsCoordinator() async throws {
        let stateKey = "CloudSyncDelegateSignInTests-\(UUID().uuidString)"
        defer { UserDefaults.standard.removeObject(forKey: stateKey) }
        let fixture = makeRealBoundaryFixture(stateKey: stateKey)
        let coordinator = PingScopeCloudSyncCoordinator(boundary: fixture.boundary)
        await coordinator.setEnabled(true)

        var oldDelegate = await fixture.host.latestDelegate()
        let weakOldDelegate = WeakCloudSyncDelegateReference(oldDelegate)
        XCTAssertNotNil(weakOldDelegate.value)
        await oldDelegate?.setActive(false)
        let checkpoint = Data([0x01, 0x02, 0x03])
        UserDefaults.standard.set(checkpoint, forKey: stateKey)
        oldDelegate?.beginFetchCheckpoint()

        if let oldDelegate {
            await oldDelegate.handleEvent(
                cloudKitAccountChangeEvent(
                    .signIn(currentUser: CKRecord.ID(recordName: "signed-in-user"))
                ),
                syncEngine: inertCloudKitSyncEngineArgument()
            )
        }
        oldDelegate = nil

        try await waitUntil {
            await fixture.host.engineCreationCount() == 2
        }

        let status = await coordinator.status
        let activeHandleCount = await fixture.host.activeHandleCount()
        let releaseCount = await fixture.host.releaseCount()
        XCTAssertEqual(status, .idle)
        XCTAssertEqual(activeHandleCount, 1)
        XCTAssertEqual(releaseCount, 1)
        XCTAssertEqual(UserDefaults.standard.data(forKey: stateKey), checkpoint)
        XCTAssertTrue(UserDefaults.standard.bool(forKey: stateKey + ".RequiresReplay"))
        XCTAssertEqual(UserDefaults.standard.data(forKey: stateKey + ".FetchCheckpoint"), checkpoint)
        XCTAssertNil(weakOldDelegate.value)
        await coordinator.setEnabled(false)
        PingScopeCKSyncEngineDelegate.clearPersistedState(for: stateKey)
    }

    func testActiveDelegateInitialSignInKeepsTheShippingBoundaryRunning() async throws {
        let fixture = makeRealBoundaryFixture()
        let coordinator = PingScopeCloudSyncCoordinator(boundary: fixture.boundary)
        await coordinator.setEnabled(true)
        let latestDelegate = await fixture.host.latestDelegate()
        let delegate = try XCTUnwrap(latestDelegate)

        await delegate.handleEvent(
            cloudKitAccountChangeEvent(
                .signIn(currentUser: CKRecord.ID(recordName: "signed-in-user"))
            ),
            syncEngine: inertCloudKitSyncEngineArgument()
        )
        try await Task.sleep(for: .milliseconds(25))

        let status = await coordinator.status
        let creationCount = await fixture.host.engineCreationCount()
        let activeHandleCount = await fixture.host.activeHandleCount()
        let releaseCount = await fixture.host.releaseCount()
        XCTAssertEqual(status, .idle)
        XCTAssertEqual(creationCount, 1)
        XCTAssertEqual(activeHandleCount, 1)
        XCTAssertEqual(releaseCount, 0)
        await coordinator.setEnabled(false)
    }

    func testDelegateSignOutEventDefersCancellationAndFullyRetiresBoundary() async throws {
        try await assertAccountLossEventFullyRetiresBoundary(
            .signOut(previousUser: CKRecord.ID(recordName: "signed-out-user"))
        )
    }

    func testDelegateAccountSwitchEventDefersCancellationAndFullyRetiresBoundary() async throws {
        try await assertAccountLossEventFullyRetiresBoundary(
            .switchAccounts(
                previousUser: CKRecord.ID(recordName: "previous-user"),
                currentUser: CKRecord.ID(recordName: "current-user")
            )
        )
    }

    func testAccountLossCancelsTheShippingBoundaryEngineOnlyOnce() async throws {
        let cancellationGate = DeferredCancellationGate()
        let fixture = makeRealBoundaryFixture(
            cancelSyncEngine: { _ in await cancellationGate.run() }
        )
        let coordinator = PingScopeCloudSyncCoordinator(boundary: fixture.boundary)
        await coordinator.setEnabled(true)
        fixture.host.setAvailability(.unavailable)
        let latestDelegate = await fixture.host.latestDelegate()
        let delegate = try XCTUnwrap(latestDelegate)

        let eventTask = Task {
            await delegate.handleEvent(
                cloudKitAccountChangeEvent(
                    .signOut(previousUser: CKRecord.ID(recordName: "signed-out-user"))
                ),
                syncEngine: inertCloudKitSyncEngineArgument()
            )
        }
        await cancellationGate.waitUntilStarted()
        await cancellationGate.release()
        await eventTask.value
        try await waitUntil { await fixture.host.activeHandleCount() == 0 }

        let boundaryCancellationCount = await fixture.host.events().filter { $0 == .cancel }.count
        XCTAssertEqual(
            boundaryCancellationCount,
            0,
            "The deferred account-loss cancellation already owns CKSyncEngine.cancelOperations()"
        )
    }

    private func assertAccountLossEventFullyRetiresBoundary(
        _ changeType: CKSyncEngine.Event.AccountChange.ChangeType,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let stateKey = "CloudSyncDelegateAccountLossTests-\(UUID().uuidString)"
        defer { UserDefaults.standard.removeObject(forKey: stateKey) }
        let cancellationGate = DeferredCancellationGate()
        let fixture = makeRealBoundaryFixture(
            stateKey: stateKey,
            cancelSyncEngine: { _ in await cancellationGate.run() }
        )
        let coordinator = PingScopeCloudSyncCoordinator(boundary: fixture.boundary)
        await coordinator.setEnabled(true)
        fixture.host.setAvailability(.unavailable)
        UserDefaults.standard.set(Data([0x0A, 0x0B, 0x0C]), forKey: stateKey)

        var oldDelegate = await fixture.host.latestDelegate()
        let weakOldDelegate = WeakCloudSyncDelegateReference(oldDelegate)
        oldDelegate?.beginFetchCheckpoint()
        let invocation = AccountChangeInvocationProbe()
        let event = cloudKitAccountChangeEvent(changeType)
        let syncEngine = inertCloudKitSyncEngineArgument()
        var eventTask: Task<Void, Never>? = Task { [oldDelegate] in
            if let oldDelegate {
                await oldDelegate.handleEvent(event, syncEngine: syncEngine)
            }
            await invocation.recordReturn()
        }

        try await waitUntil { await cancellationGate.hasStarted() }
        try await waitUntil { await invocation.hasReturned() }
        try await waitUntil { await coordinator.status == .checkingAccount }
        try await waitUntil { UserDefaults.standard.data(forKey: stateKey) == nil }

        let cancellationStarted = await cancellationGate.hasStarted()
        let eventReturnedBeforeCancellation = await invocation.hasReturned()
        let statusWhileCancellationIsSuspended = await coordinator.status
        let activeHandlesWhileCancellationIsSuspended = await fixture.host.activeHandleCount()

        await cancellationGate.release()
        await eventTask?.value
        eventTask = nil
        oldDelegate = nil

        try await waitUntil { await fixture.host.activeHandleCount() == 0 }
        let status = await coordinator.status
        let uploadAfterAccountLoss = try await coordinator.upload(samples: [], hosts: [])
        let releaseCount = await fixture.host.releaseCount()

        XCTAssertTrue(cancellationStarted, file: file, line: line)
        XCTAssertTrue(eventReturnedBeforeCancellation, file: file, line: line)
        XCTAssertEqual(statusWhileCancellationIsSuspended, .checkingAccount, file: file, line: line)
        XCTAssertEqual(activeHandlesWhileCancellationIsSuspended, 1, file: file, line: line)
        XCTAssertEqual(status, .accountUnavailable, file: file, line: line)
        XCTAssertFalse(uploadAfterAccountLoss, file: file, line: line)
        XCTAssertEqual(releaseCount, 1, file: file, line: line)
        XCTAssertNil(UserDefaults.standard.data(forKey: stateKey), file: file, line: line)
        XCTAssertFalse(UserDefaults.standard.bool(forKey: stateKey + ".RequiresReplay"), file: file, line: line)
        XCTAssertNil(UserDefaults.standard.data(forKey: stateKey + ".FetchCheckpoint"), file: file, line: line)
        XCTAssertNil(weakOldDelegate.value, file: file, line: line)
    }

    func testBlockedCancellationAfterFailedStartupReleasesEngineAndAllowsRestart() async throws {
        let fixture = makeRealBoundaryFixture(forceCancelTimeout: .milliseconds(100))
        let gate = DeferredCancellationGate()
        fixture.host.setCancellationHook { await gate.run() }
        fixture.host.setSendHook { delegate in await delegate.setActive(false) }
        let outcome = await TimeoutRace.run(.seconds(2), joinTimeout: .zero) {
            try await fixture.boundary.start()
        }
        let events = await fixture.host.events()
        await gate.release()
        guard case let .failure(failure) = outcome else { return XCTFail("Expected bounded startup failure") }
        XCTAssertEqual(failure.error as? CloudSyncBoundaryError, .inactive)
        XCTAssertEqual(events.suffix(2), [.cancel, .release])
        fixture.host.setSendHook { _ in }
        try await fixture.boundary.start()
        await fixture.boundary.stop()
        let releases = await fixture.host.events().filter { $0 == .release }
        XCTAssertEqual(releases.count, 2)
    }

    func testBlockedEngineCancellationStillReleasesHandleAndAllowsRestart() async throws {
        let fixture = makeRealBoundaryFixture(forceCancelTimeout: .milliseconds(100))
        let gate = DeferredCancellationGate()
        fixture.host.setCancellationHook { await gate.run() }
        try await fixture.boundary.start()
        let outcome = await TimeoutRace.run(.seconds(2), joinTimeout: .zero) {
            await fixture.boundary.stop()
        }
        let events = await fixture.host.events()
        await gate.release()
        guard case .success = outcome else { return XCTFail("CloudKit cancellation blocked shutdown") }
        XCTAssertEqual(events.suffix(2), [.cancel, .release])
        await assertBoundaryIsInactive(fixture.boundary)
        try await fixture.boundary.start()
        await fixture.boundary.stop()
        let finalEvents = await fixture.host.events()
        XCTAssertEqual(finalEvents.filter { $0 == .release }.count, 2)
    }

    func testRealBoundaryStartedStopReleasesEngineWithoutDeletingSharedSubscriptionAndBecomesInactive() async throws {
        let fixture = makeRealBoundaryFixture()

        try await fixture.boundary.start()
        await fixture.boundary.stop()
        await fixture.boundary.stop()

        let events = await fixture.host.events()
        XCTAssertEqual(events, [
            .prepareResources,
            .createEngine(subscriptionID: fixture.subscriptionID),
            .addDatabaseChanges,
            .sendChanges,
            .fetchChanges,
            .cancel,
            .release
        ], "stopping a device must not delete the CKDatabaseSubscription shared by peer devices")
        await assertBoundaryIsInactive(fixture.boundary)
    }

    func testRealBoundaryReturnsOnlyDelegateConfirmedRecordSaveIDs() async throws {
        let confirmed = PingSampleRecordMapper.record(from: .success(hostID: UUID(), latency: .milliseconds(1)))
        let failed = PingSampleRecordMapper.record(from: .success(hostID: UUID(), latency: .milliseconds(2)))
        let fixture = makeRealBoundaryFixture(failedRecordSaveIDs: [failed.recordID])
        try await fixture.boundary.start()

        let result = try await fixture.boundary.upload(records: [confirmed, failed], deletions: [])

        XCTAssertEqual(result.requestedRecordIDs, [confirmed.recordID, failed.recordID])
        XCTAssertEqual(result.confirmedRecordIDs, [confirmed.recordID])
        XCTAssertEqual(Set(result.failedRecordSaveErrors.keys), [failed.recordID])
        XCTAssertFalse(result.allRecordsConfirmed)
        await fixture.boundary.stop()
    }

    func testUnavailableOrNonPrivateAccountBailsOutWithoutSyncOrRecordCreation() async throws {
        for availability in [CloudSyncAccountAvailability.unavailable, .notPrivateAccount] {
            let boundary = FakeCloudSyncBoundary(availability: availability)
            let builder = CountingCloudSyncRecordBuilder()
            let coordinator = PingScopeCloudSyncCoordinator(boundary: boundary, recordBuilder: builder)
            await coordinator.setEnabled(true)
            _ = try await coordinator.upload(samples: [.failure(hostID: UUID(), reason: .timeout)], hosts: [])
            let stats = await boundary.stats()
            let recordCount = await builder.count()
            let status = await coordinator.status
            XCTAssertEqual(stats.startCount, 0)
            XCTAssertEqual(recordCount, 0)
            XCTAssertEqual(stats.uploadedRecordCount, 0)
            XCTAssertEqual(status, .accountUnavailable)
        }
    }

    func testDisablingDuringStartupStopsBoundaryAndPreventsLateUpload() async throws {
        let boundary = SuspendingCloudSyncBoundary()
        let builder = CountingCloudSyncRecordBuilder()
        let coordinator = PingScopeCloudSyncCoordinator(boundary: boundary, recordBuilder: builder)

        let enabling = Task { await coordinator.setEnabled(true) }
        try await Task.sleep(for: .milliseconds(10))
        await coordinator.setEnabled(false)
        await enabling.value
        _ = try await coordinator.upload(
            samples: [.success(hostID: UUID(), latency: .milliseconds(1))],
            hosts: []
        )

        let stopCount = await boundary.stopCount()
        let uploadCount = await boundary.uploadCount()
        let recordCount = await builder.count()
        XCTAssertGreaterThanOrEqual(stopCount, 1)
        XCTAssertEqual(uploadCount, 0)
        XCTAssertEqual(recordCount, 0)
    }

    func testApplyingRemoteSampleRecordsIsIdempotentAndDeletionPropagates() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("CloudSyncCoordinatorTests-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: url) }
        let store = SQLiteHistoryStore(url: url)
        let sample = PingResult.success(
            hostID: UUID(),
            latency: .milliseconds(15),
            timestamp: Date(timeIntervalSince1970: 500),
            location: SampleLocation(latitude: 37.3, longitude: -122.0),
            networkInterface: "wifi",
            networkName: "Home",
            isVPN: true
        )
        let record = PingSampleRecordMapper.record(from: sample)

        try await CloudSyncRemoteChangeApplier.apply(sampleRecords: [record], to: store)
        try await CloudSyncRemoteChangeApplier.apply(sampleRecords: [record], to: store)
        var stored = await store.samples(hostID: sample.hostID, since: .distantPast, limit: 10)
        XCTAssertEqual(stored, [sample])

        try await CloudSyncRemoteChangeApplier.deleteSampleRecordIDs([record.recordID], from: store)
        stored = await store.samples(hostID: sample.hostID, since: .distantPast, limit: 10)
        XCTAssertEqual(stored, [])
    }

    func testSQLiteSyncCursorTracksLocalRowsAndTreatsRemoteRowsAsAlreadySynced() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("CloudSyncCursorTests-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: url) }
        let store = SQLiteHistoryStore(url: url)
        let local = PingResult.success(
            hostID: UUID(),
            latency: .milliseconds(10),
            timestamp: Date(timeIntervalSince1970: 123_456)
        )
        let remote = PingResult.failure(hostID: UUID(), reason: .timeout)

        try await store.appendAndWait([local])
        try await store.upsertRemoteSamples([remote])
        var unsynced = try await store.unsyncedSamples(limit: 300)
        XCTAssertEqual(unsynced.map(\.id), [local.id])
        XCTAssertEqual(try XCTUnwrap(unsynced.first?.latency).milliseconds, 10, accuracy: 0.01)

        try await store.markSamplesSynced(ids: [local.id])
        unsynced = try await store.unsyncedSamples(limit: 300)
        XCTAssertEqual(unsynced, [])
    }

    func testCloudSyncingAppendAndWaitReturnsAfterDurabilityWhileUploadIsSuspended() async throws {
        let historyStore = OutboxHistoryStore()
        let boundary = GatedCloudSyncBoundary()
        let hostStore = LockedSharedHostStore(state: SharedHostStoreState(hosts: []))
        let suiteName = "CloudSyncNonblockingAppendTests-\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }
        let service = PingScopeCloudSyncService(
            historyStore: historyStore,
            hostStore: hostStore,
            boundary: boundary,
            recordBuilder: DefaultCloudSyncRecordBuilder(),
            registrySuiteName: suiteName
        )
        let syncingStore = CloudSyncingHistoryStore(destination: historyStore, service: service)
        let sample = PingResult.success(hostID: UUID(), latency: .milliseconds(12))
        await service.setEnabled(true, hosts: [])
        await boundary.suspendSampleUploads()
        let completion = AsyncCompletionProbe()

        let append = Task {
            try await syncingStore.appendAndWait([sample])
            await completion.finish()
        }
        try await waitUntil { await boundary.sampleUploadAttemptCount() == 1 }

        let didFinishAppend = await completion.isFinished()
        XCTAssertTrue(didFinishAppend)

        await boundary.resumeSampleUploads()
        try await append.value
        try await waitUntil { await historyStore.unsyncedIDs().isEmpty }
        await service.setEnabled(false, hosts: [])
    }

    func testDrainCoalescesAppendSignalsAndKeepsOneSampleUploadInFlight() async throws {
        let historyStore = OutboxHistoryStore()
        let boundary = GatedCloudSyncBoundary()
        let hostStore = LockedSharedHostStore(state: SharedHostStoreState(hosts: []))
        let suiteName = "CloudSyncDrainCoalescingTests-\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }
        let service = PingScopeCloudSyncService(
            historyStore: historyStore,
            hostStore: hostStore,
            boundary: boundary,
            recordBuilder: DefaultCloudSyncRecordBuilder(),
            registrySuiteName: suiteName
        )
        let syncingStore = CloudSyncingHistoryStore(destination: historyStore, service: service)
        let samples = (0..<3).map { offset in
            PingResult.success(
                hostID: UUID(),
                latency: .milliseconds(Double(offset + 1)),
                timestamp: Date(timeIntervalSince1970: Double(offset + 1))
            )
        }
        await service.setEnabled(true, hosts: [])
        await boundary.suspendSampleUploads()

        let first = Task { try await syncingStore.appendAndWait([samples[0]]) }
        try await waitUntil { await boundary.sampleUploadAttemptCount() == 1 }
        let second = Task { try await syncingStore.appendAndWait([samples[1]]) }
        let third = Task { try await syncingStore.appendAndWait([samples[2]]) }
        try await waitUntil { await historyStore.unsyncedIDs().count == 3 }

        await boundary.resumeSampleUploads()
        try await first.value
        try await second.value
        try await third.value
        try await waitUntil { await historyStore.unsyncedIDs().isEmpty }

        let batches = await boundary.sampleUploadBatches()
        XCTAssertEqual(batches.map(\.count), [1, 2])
        XCTAssertEqual(Set(batches.flatMap { $0 }), Set(samples.map(\.id)))
        let maximumConcurrentUploads = await boundary.maximumConcurrentSampleUploads()
        XCTAssertEqual(maximumConcurrentUploads, 1)
        await service.setEnabled(false, hosts: [])
    }

    func testRepeatedEnableDuringUploadDoesNotStopTheActiveDrain() async throws {
        let historyStore = OutboxHistoryStore()
        let boundary = GatedCloudSyncBoundary()
        let hostStore = LockedSharedHostStore(state: SharedHostStoreState(hosts: []))
        let suiteName = "CloudSyncRepeatedEnableTests-\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }
        let service = PingScopeCloudSyncService(
            historyStore: historyStore,
            hostStore: hostStore,
            boundary: boundary,
            recordBuilder: DefaultCloudSyncRecordBuilder(),
            registrySuiteName: suiteName
        )
        let syncingStore = CloudSyncingHistoryStore(destination: historyStore, service: service)
        let sample = PingResult.success(hostID: UUID(), latency: .milliseconds(8))
        await service.setEnabled(true, hosts: [])
        await boundary.suspendSampleUploads()

        try await syncingStore.appendAndWait([sample])
        try await waitUntil { await boundary.sampleUploadAttemptCount() == 1 }
        await service.setEnabled(true, hosts: [])
        await boundary.resumeSampleUploads()
        try await waitUntil { await historyStore.unsyncedIDs().isEmpty }

        let batches = await boundary.sampleUploadBatches()
        XCTAssertEqual(batches, [[sample.id]])
        await service.setEnabled(false, hosts: [])
    }

    func testEnableRequestedDuringSuspendedDisableWinsLifecycleAndOwnsNewDrain() async throws {
        let historyStore = OutboxHistoryStore()
        let boundary = GatedCloudSyncBoundary()
        let hostStore = LockedSharedHostStore(state: SharedHostStoreState(hosts: []))
        let suiteName = "CloudSyncDisableReenableRaceTests-\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }
        let service = PingScopeCloudSyncService(
            historyStore: historyStore,
            hostStore: hostStore,
            boundary: boundary,
            recordBuilder: DefaultCloudSyncRecordBuilder(),
            registrySuiteName: suiteName
        )
        let syncingStore = CloudSyncingHistoryStore(destination: historyStore, service: service)
        await service.setEnabled(true, hosts: [])
        await boundary.suspendStops()

        let disabling = Task { await service.setEnabled(false, hosts: []) }
        try await waitUntil { await boundary.stopAttemptCount() == 1 }
        let enabling = Task { await service.setEnabled(true, hosts: []) }
        try await Task.sleep(for: .milliseconds(25))
        await boundary.resumeStops()
        await disabling.value
        await enabling.value

        let sample = PingResult.success(hostID: UUID(), latency: .milliseconds(6))
        try await syncingStore.appendAndWait([sample])
        // Wait for the drain instead of a fixed sleep: under CI load the
        // re-enabled drain can take longer than 25ms to claim the sample.
        try await waitUntil { await historyStore.unsyncedIDs().isEmpty }

        let status = await service.status()
        let unsyncedIDs = await historyStore.unsyncedIDs()
        XCTAssertEqual(status, .idle)
        XCTAssertEqual(unsyncedIDs, [])
        await service.setEnabled(false, hosts: [])
    }

    func testOldDrainResumingUnsyncedReadAfterReenableCannotUploadItsStaleSnapshot() async throws {
        let historyStore = OutboxHistoryStore()
        let boundary = GatedCloudSyncBoundary()
        let hostStore = LockedSharedHostStore(state: SharedHostStoreState(hosts: []))
        let suiteName = "CloudSyncStaleReadDrainTests-\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }
        let service = PingScopeCloudSyncService(
            historyStore: historyStore,
            hostStore: hostStore,
            boundary: boundary,
            recordBuilder: DefaultCloudSyncRecordBuilder(),
            registrySuiteName: suiteName
        )
        let syncingStore = CloudSyncingHistoryStore(destination: historyStore, service: service)
        let sample = PingResult.success(hostID: UUID(), latency: .milliseconds(11))
        await service.setEnabled(true, hosts: [])
        await historyStore.suspendNextUnsyncedRead()

        try await syncingStore.appendAndWait([sample])
        try await waitUntil { await historyStore.suspendedUnsyncedReadCount() == 1 }
        let disabling = Task { await service.setEnabled(false, hosts: []) }
        try await waitUntil { await boundary.stopAttemptCount() == 1 }
        let enabling = Task { await service.setEnabled(true, hosts: []) }
        try await waitUntil { await boundary.sampleUploadAttemptCount() == 1 }

        await historyStore.resumeUnsyncedReads()
        await disabling.value
        await enabling.value
        try await Task.sleep(for: .milliseconds(25))

        let batches = await boundary.sampleUploadBatches()
        XCTAssertEqual(batches, [[sample.id]])
        await service.setEnabled(false, hosts: [])
    }

    func testLocalAcknowledgementRetriesWithoutReuploadingConfirmedSampleIDs() async throws {
        let historyStore = OutboxHistoryStore(markFailures: 1)
        let boundary = GatedCloudSyncBoundary()
        let hostStore = LockedSharedHostStore(state: SharedHostStoreState(hosts: []))
        let suiteName = "CloudSyncAcknowledgementRetryTests-\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }
        let service = PingScopeCloudSyncService(
            historyStore: historyStore,
            hostStore: hostStore,
            boundary: boundary,
            recordBuilder: DefaultCloudSyncRecordBuilder(),
            registrySuiteName: suiteName
        )
        let syncingStore = CloudSyncingHistoryStore(destination: historyStore, service: service)
        let sample = PingResult.success(hostID: UUID(), latency: .milliseconds(9))
        await service.setEnabled(true, hosts: [])

        try await syncingStore.appendAndWait([sample])
        try await waitUntil { await historyStore.unsyncedIDs().isEmpty }

        let markAttempts = await historyStore.markAttemptCount()
        let sampleBatches = await boundary.sampleUploadBatches()
        XCTAssertEqual(markAttempts, 2)
        XCTAssertEqual(sampleBatches, [[sample.id]])
        await service.setEnabled(false, hosts: [])
    }

    func testPartialRecordSaveAcknowledgesOnlyCloudKitConfirmedSampleIDs() async throws {
        let historyStore = OutboxHistoryStore()
        let boundary = GatedCloudSyncBoundary()
        let hostStore = LockedSharedHostStore(state: SharedHostStoreState(hosts: []))
        let suiteName = "CloudSyncPartialSaveTests-\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }
        let service = PingScopeCloudSyncService(
            historyStore: historyStore,
            hostStore: hostStore,
            boundary: boundary,
            recordBuilder: DefaultCloudSyncRecordBuilder(),
            registrySuiteName: suiteName
        )
        let syncingStore = CloudSyncingHistoryStore(destination: historyStore, service: service)
        let confirmed = PingResult.success(hostID: UUID(), latency: .milliseconds(7))
        let failed = PingResult.success(hostID: UUID(), latency: .milliseconds(8))
        await service.setEnabled(true, hosts: [])
        await boundary.failSampleSaves(ids: [failed.id])

        try await syncingStore.appendAndWait([confirmed, failed])
        try await waitUntil { await boundary.sampleUploadAttemptCount() == 1 }
        try await Task.sleep(for: .milliseconds(25))

        let unsyncedIDs = await historyStore.unsyncedIDs()
        let markAttempts = await historyStore.markAttemptCount()
        XCTAssertEqual(unsyncedIDs, [failed.id])
        XCTAssertEqual(markAttempts, 1)
        await service.setEnabled(false, hosts: [])
    }

    func testRemoteHostBatchIsSanitizedIndexedAndCappedAt64() async throws {
        let fixture = makeServiceFixture(hosts: [])
        defer { fixture.cleanup() }
        let invalid = HostConfig(displayName: "   ", address: "invalid.example")
        let validHosts = (0..<65).map { index in
            HostConfig(
                displayName: "  Remote \(index)  ",
                address: "  host-\(index).example  ",
                interval: .milliseconds(1),
                timeout: .seconds(120)
            )
        }
        let records = try ([invalid] + validHosts).map {
            try MonitoredHostRecordMapper.record(from: $0, modifiedAt: .now)
        }

        await fixture.service.applyRemoteChanges(records: records)

        let applied = try XCTUnwrap(fixture.hostStore.load().state?.hosts)
        XCTAssertEqual(applied.count, 64)
        XCTAssertEqual(Set(applied.map(\.id)), Set(validHosts.prefix(64).map(\.id)))
        XCTAssertTrue(applied.allSatisfy { !$0.displayName.hasPrefix(" ") && !$0.displayName.hasSuffix(" ") })
        XCTAssertTrue(applied.allSatisfy { $0.interval == .milliseconds(250) && $0.timeout == .seconds(60) })
        XCTAssertEqual(fixture.hostStore.saveCount(), 1)
    }

    func testRemoteVersionMetadataAdvancesOnlyAfterHostStoreSaveSucceeds() async throws {
        let hostID = UUID()
        let local = HostConfig(id: hostID, displayName: "Local", address: "local.example")
        let remote = HostConfig(id: hostID, displayName: "Remote", address: "remote.example")
        let hostStore = FailingOnceSharedHostStore(state: SharedHostStoreState(hosts: [local]))
        let boundary = RecordingCloudSyncBoundary(failingUploadAttempts: [])
        let suiteName = "CloudSyncRemoteSaveRetryTests-\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }
        let service = PingScopeCloudSyncService(
            historyStore: InMemoryHistoryStore(),
            hostStore: hostStore,
            boundary: boundary,
            recordBuilder: DefaultCloudSyncRecordBuilder(),
            registrySuiteName: suiteName
        )
        let record = try MonitoredHostRecordMapper.record(
            from: remote,
            modifiedAt: Date(timeIntervalSince1970: 10_000)
        )

        await service.applyRemoteChanges(records: [record])
        XCTAssertEqual(hostStore.load().state?.hosts, [local])

        await service.applyRemoteChanges(records: [record])
        XCTAssertEqual(hostStore.load().state?.hosts, [remote])
        XCTAssertEqual(hostStore.saveAttemptCount(), 2)
    }

    func testRemoteHostVersionsPersistOnceForTheWholeBatch() async throws {
        let hostStore = LockedSharedHostStore(state: SharedHostStoreState(hosts: []))
        let boundary = RecordingCloudSyncBoundary(failingUploadAttempts: [])
        let persistenceCounter = LockedCounter()
        let suiteName = "CloudSyncRemoteBatchPersistenceTests-\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }
        let service = PingScopeCloudSyncService(
            historyStore: InMemoryHistoryStore(),
            hostStore: hostStore,
            boundary: boundary,
            recordBuilder: DefaultCloudSyncRecordBuilder(),
            registrySuiteName: suiteName,
            registryPersistenceObserver: { persistenceCounter.increment() }
        )
        let records = try (0..<3).map { index in
            try MonitoredHostRecordMapper.record(
                from: HostConfig(displayName: "Remote \(index)", address: "host-\(index).example"),
                modifiedAt: Date(timeIntervalSince1970: Double(1_000 + index))
            )
        }

        await service.applyRemoteChanges(records: records)

        XCTAssertEqual(persistenceCounter.value(), 1)
        XCTAssertEqual(hostStore.saveCount(), 1)
    }

    func testDelegateStateReportsMixedSaveConfirmationAndCompactsOutcomeCaches() async {
        let state = PingScopeCKSyncEngineDelegateState()
        let confirmed = PingSampleRecordMapper.record(from: .success(hostID: UUID(), latency: .milliseconds(1)))
        let failed = PingSampleRecordMapper.record(from: .success(hostID: UUID(), latency: .milliseconds(2)))
        await state.setActive(true)
        await state.prepare(records: [confirmed, failed], deletions: [])
        await state.stage([confirmed, failed])
        await state.recordSaveResults(
            savedRecordIDs: [confirmed.recordID],
            failures: [failed.recordID: CKError(.networkFailure)]
        )
        await state.remove([confirmed.recordID])

        let result = await state.consumeSaveConfirmation(for: [confirmed.recordID, failed.recordID])
        let failedStagedRecord = await state.record(for: failed.recordID)
        let counts = await state.cacheCounts()

        XCTAssertEqual(result.confirmedRecordIDs, [confirmed.recordID])
        XCTAssertEqual(Set(result.failedRecordSaveErrors.keys), [failed.recordID])
        XCTAssertFalse(result.allRecordsConfirmed)
        XCTAssertNil(failedStagedRecord)
        XCTAssertEqual(counts.stagedRecords, 0)
        XCTAssertEqual(counts.awaitingRecordSaves, 0)
        XCTAssertEqual(counts.confirmedRecordSaves, 0)
        XCTAssertEqual(counts.failedRecordSaves, 0)
    }

    func testDelegateStatePartitionKeepsStagedAndDeletionsDropsUnstagedSaves() async {
        let state = PingScopeCKSyncEngineDelegateState()
        let staged = PingSampleRecordMapper.record(from: .success(hostID: UUID(), latency: .milliseconds(1)))
        let unstagedID = CKRecord.ID(recordName: UUID().uuidString, zoneID: PingScopeCloudKitModel.zoneID)
        let deletionID = CKRecord.ID(recordName: UUID().uuidString, zoneID: PingScopeCloudKitModel.zoneID)
        await state.setActive(true)
        await state.stage([staged])

        let pending: [CKSyncEngine.PendingRecordZoneChange] = [
            .saveRecord(unstagedID),
            .saveRecord(staged.recordID),
            .deleteRecord(deletionID),
        ]
        let partition = await state.partitionPendingSaves(pending)

        XCTAssertEqual(partition.kept, [.saveRecord(staged.recordID), .deleteRecord(deletionID)])
        XCTAssertEqual(partition.unstagedSaves, [.saveRecord(unstagedID)])
    }

    func testDefinitiveBoundaryStopClearsTerminalDelegateCaches() async {
        let state = PingScopeCKSyncEngineDelegateState()
        let record = PingSampleRecordMapper.record(from: .success(hostID: UUID(), latency: .milliseconds(1)))
        let deletionID = CKRecord.ID(recordName: UUID().uuidString, zoneID: PingScopeCloudKitModel.zoneID)
        await state.setActive(true)
        await state.prepare(records: [record], deletions: [deletionID])
        await state.stage([record])
        await state.recordSaveResults(
            savedRecordIDs: [],
            failures: [record.recordID: CKError(.networkFailure)]
        )
        await state.recordDeleteFailures([deletionID: CKError(.networkFailure)])

        _ = await state.deactivateAndAwaitDeferredCancellation()

        let counts = await state.cacheCounts()
        XCTAssertEqual(counts.stagedRecords, 0)
        XCTAssertEqual(counts.awaitingRecordSaves, 0)
        XCTAssertEqual(counts.confirmedRecordSaves, 0)
        XCTAssertEqual(counts.failedRecordSaves, 0)
        XCTAssertEqual(counts.failedDeletions, 0)
        XCTAssertEqual(counts.awaitingDeletions, 0)
        XCTAssertEqual(counts.confirmedDeletions, 0)
    }

    func testDefinitiveBoundaryStopAwaitsAndReleasesDeferredCancellationLifetime() async {
        let state = PingScopeCKSyncEngineDelegateState()
        let gate = DeferredCancellationGate()
        var lifetimeToken: DeferredCancellationLifetimeToken? = .init()
        let weakLifetimeToken = WeakDeferredCancellationLifetimeToken(lifetimeToken)
        await state.setActive(true)

        await state.scheduleCancellation(operation: { [lifetimeToken] in
            await gate.run()
            _ = lifetimeToken
        })
        lifetimeToken = nil
        await gate.waitUntilStarted()
        XCTAssertNotNil(weakLifetimeToken.value)

        let definitiveStop = Task {
            await state.deactivateAndAwaitDeferredCancellation()
        }
        await Task.yield()
        XCTAssertNotNil(weakLifetimeToken.value)

        await gate.release()
        _ = await definitiveStop.value

        XCTAssertNil(weakLifetimeToken.value)
    }

    func testStaleUploadPreparationAfterDefinitiveStopCannotRepopulateDelegateCaches() async {
        let state = PingScopeCKSyncEngineDelegateState()
        let record = PingSampleRecordMapper.record(from: .success(hostID: UUID(), latency: .milliseconds(1)))
        await state.setActive(true)

        let staleUploadObservedActiveState = await state.isActive()
        _ = await state.deactivateAndAwaitDeferredCancellation()
        XCTAssertTrue(staleUploadObservedActiveState)
        await state.prepare(records: [record], deletions: [])

        let counts = await state.cacheCounts()
        XCTAssertEqual(counts.stagedRecords, 0)
        XCTAssertEqual(counts.awaitingRecordSaves, 0)
        XCTAssertEqual(counts.confirmedRecordSaves, 0)
        XCTAssertEqual(counts.failedRecordSaves, 0)
        XCTAssertEqual(counts.failedDeletions, 0)
    }

    func testAcknowledgementExhaustionRetainsConfirmationAndLaterSignalDoesNotReuploadIt() async throws {
        let historyStore = OutboxHistoryStore(markFailures: 3)
        let boundary = GatedCloudSyncBoundary()
        let hostStore = LockedSharedHostStore(state: SharedHostStoreState(hosts: []))
        let suiteName = "CloudSyncAcknowledgementExhaustionTests-\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }
        let service = PingScopeCloudSyncService(
            historyStore: historyStore,
            hostStore: hostStore,
            boundary: boundary,
            recordBuilder: DefaultCloudSyncRecordBuilder(),
            registrySuiteName: suiteName
        )
        let syncingStore = CloudSyncingHistoryStore(destination: historyStore, service: service)
        let confirmed = PingResult.success(hostID: UUID(), latency: .milliseconds(4))
        let later = PingResult.success(hostID: UUID(), latency: .milliseconds(5))
        await service.setEnabled(true, hosts: [])

        try await syncingStore.appendAndWait([confirmed])
        try await waitUntil { await historyStore.markAttemptCount() == 3 }
        try await Task.sleep(for: .milliseconds(30))
        let exhaustedUnsyncedIDs = await historyStore.unsyncedIDs()
        let exhaustedBatches = await boundary.sampleUploadBatches()
        XCTAssertEqual(exhaustedUnsyncedIDs, [confirmed.id])
        XCTAssertEqual(exhaustedBatches, [[confirmed.id]])

        try await syncingStore.appendAndWait([later])
        try await waitUntil { await historyStore.unsyncedIDs().isEmpty }
        let batches = await boundary.sampleUploadBatches()
        let markAttempts = await historyStore.markAttemptCount()
        XCTAssertEqual(batches, [[confirmed.id], [later.id]])
        XCTAssertEqual(markAttempts, 5)
        await service.setEnabled(false, hosts: [])
    }

    func testOldAcknowledgementReturningAfterReenableCannotClearNewLifecycleConfirmation() async throws {
        let historyStore = OutboxHistoryStore()
        let boundary = GatedCloudSyncBoundary()
        let hostStore = LockedSharedHostStore(state: SharedHostStoreState(hosts: []))
        let suiteName = "CloudSyncStaleAcknowledgementTests-\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }
        let service = PingScopeCloudSyncService(
            historyStore: historyStore,
            hostStore: hostStore,
            boundary: boundary,
            recordBuilder: DefaultCloudSyncRecordBuilder(),
            registrySuiteName: suiteName
        )
        let syncingStore = CloudSyncingHistoryStore(destination: historyStore, service: service)
        let oldSample = PingResult.success(hostID: UUID(), latency: .milliseconds(21))
        let newSample = PingResult.success(hostID: UUID(), latency: .milliseconds(22))
        let laterSample = PingResult.success(hostID: UUID(), latency: .milliseconds(23))
        await service.setEnabled(true, hosts: [])
        await historyStore.suspendNextSuccessfulMarkAfterMutation()

        try await syncingStore.appendAndWait([oldSample])
        try await waitUntil { await historyStore.suspendedSuccessfulMarkCount() == 1 }
        try await historyStore.appendAndWait([newSample])
        await historyStore.failNextMarkAttempts(3)

        let disabling = Task { await service.setEnabled(false, hosts: []) }
        try await waitUntil { await boundary.stopAttemptCount() == 1 }
        let enabling = Task { await service.setEnabled(true, hosts: []) }
        try await waitUntil { await historyStore.markAttemptCount() == 4 }
        await enabling.value

        await historyStore.resumeSuccessfulMarks()
        await disabling.value
        try await syncingStore.appendAndWait([laterSample])
        try await waitUntil { await historyStore.unsyncedIDs().isEmpty }

        let batches = await boundary.sampleUploadBatches()
        XCTAssertEqual(batches, [[oldSample.id], [newSample.id], [laterSample.id]])
        await service.setEnabled(false, hosts: [])
    }

    func testDisableCancelsAcknowledgementBackoffAndReenableStartsFreshUpload() async throws {
        let historyStore = OutboxHistoryStore(markFailures: 1, markFailureDelay: .seconds(5))
        let boundary = GatedCloudSyncBoundary()
        let hostStore = LockedSharedHostStore(state: SharedHostStoreState(hosts: []))
        let suiteName = "CloudSyncAcknowledgementCancellationTests-\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }
        let service = PingScopeCloudSyncService(
            historyStore: historyStore,
            hostStore: hostStore,
            boundary: boundary,
            recordBuilder: DefaultCloudSyncRecordBuilder(),
            registrySuiteName: suiteName
        )
        let syncingStore = CloudSyncingHistoryStore(destination: historyStore, service: service)
        let sample = PingResult.success(hostID: UUID(), latency: .milliseconds(3))
        await service.setEnabled(true, hosts: [])

        try await syncingStore.appendAndWait([sample])
        try await waitUntil { await historyStore.markAttemptCount() == 1 }
        await service.setEnabled(false, hosts: [])

        let stoppedUnsyncedIDs = await historyStore.unsyncedIDs()
        let stoppedMarkAttempts = await historyStore.markAttemptCount()
        XCTAssertEqual(stoppedUnsyncedIDs, [sample.id])
        XCTAssertEqual(stoppedMarkAttempts, 1)
        await service.setEnabled(true, hosts: [])
        try await waitUntil { await historyStore.unsyncedIDs().isEmpty }
        let batches = await boundary.sampleUploadBatches()
        XCTAssertEqual(batches, [[sample.id], [sample.id]])
        await service.setEnabled(false, hosts: [])
    }

    func testDrainSplits301DurableRowsInto300And1RecordUploads() async throws {
        let historyStore = OutboxHistoryStore()
        let boundary = GatedCloudSyncBoundary()
        let hostStore = LockedSharedHostStore(state: SharedHostStoreState(hosts: []))
        let suiteName = "CloudSyncBatchBoundTests-\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }
        let service = PingScopeCloudSyncService(
            historyStore: historyStore,
            hostStore: hostStore,
            boundary: boundary,
            recordBuilder: DefaultCloudSyncRecordBuilder(),
            registrySuiteName: suiteName
        )
        let syncingStore = CloudSyncingHistoryStore(destination: historyStore, service: service)
        let samples = (0..<301).map { offset in
            PingResult.success(
                hostID: UUID(),
                latency: .milliseconds(Double(offset + 1)),
                timestamp: Date(timeIntervalSince1970: Double(offset + 1))
            )
        }
        await service.setEnabled(true, hosts: [])

        try await syncingStore.appendAndWait(samples)
        try await waitUntil { await historyStore.unsyncedIDs().isEmpty }

        let batches = await boundary.sampleUploadBatches()
        XCTAssertEqual(batches.map(\.count), [300, 1])
        XCTAssertEqual(Set(batches.flatMap { $0 }), Set(samples.map(\.id)))
        await service.setEnabled(false, hosts: [])
    }

    func testHostConflictPolicyUsesNewestModifiedDateAndLocalWinsTies() {
        let id = UUID()
        let local = CloudSyncHostVersion(
            config: HostConfig(id: id, displayName: "Local", address: "local.example"),
            modifiedAt: Date(timeIntervalSince1970: 100)
        )
        let olderRemote = CloudSyncHostVersion(
            config: HostConfig(id: id, displayName: "Older", address: "old.example"),
            modifiedAt: Date(timeIntervalSince1970: 99)
        )
        let newerRemote = CloudSyncHostVersion(
            config: HostConfig(id: id, displayName: "Newer", address: "new.example"),
            modifiedAt: Date(timeIntervalSince1970: 101)
        )
        let tiedRemote = CloudSyncHostVersion(
            config: HostConfig(id: id, displayName: "Tie", address: "tie.example"),
            modifiedAt: local.modifiedAt
        )

        XCTAssertEqual(CloudSyncConflictResolver.resolve(local: local, remote: olderRemote), local)
        XCTAssertEqual(CloudSyncConflictResolver.resolve(local: local, remote: newerRemote), newerRemote)
        XCTAssertEqual(CloudSyncConflictResolver.resolve(local: local, remote: tiedRemote), local)
    }

    func testFastPeerClockLocalEditWinsAndRedeliveryDoesNotRevertIt() async throws {
        let host = HostConfig(displayName: "Local", address: "local.example")
        let remote = HostConfig(id: host.id, displayName: "Remote", address: "remote.example")
        let localEdit = HostConfig(id: host.id, displayName: "Local Edit", address: "edited.example")
        let fixture = makeServiceFixture(hosts: [host])
        defer { fixture.cleanup() }
        await fixture.service.setEnabled(true, hosts: [host])
        await fixture.boundary.resetUploads()

        // Peer clock is one hour ahead: beyond the old 300s bound, but inside
        // the supported one-day skew horizon.
        let remoteDate = Date().addingTimeInterval(3_600)
        let remoteRecord = try MonitoredHostRecordMapper.record(from: remote, modifiedAt: remoteDate)
        await fixture.service.applyRemoteChanges(records: [remoteRecord])
        XCTAssertEqual(fixture.hostStore.load().state?.hosts.first?.displayName, "Remote")

        try fixture.hostStore.save(SharedHostStoreState(hosts: [localEdit]))
        await fixture.service.uploadHosts([localEdit], modifiedAt: Date().addingTimeInterval(1))
        let uploaded = await fixture.boundary.uploadedHostVersions()
        let localVersion = try XCTUnwrap(uploaded.first)
        XCTAssertGreaterThan(
            localVersion.modifiedAt,
            remoteDate,
            "the local edit must out-rank the ahead-clock peer version"
        )

        // Redelivery of the peer's original record must not revert the edit.
        await fixture.service.applyRemoteChanges(records: [remoteRecord])
        XCTAssertEqual(fixture.hostStore.load().state?.hosts.first?.displayName, "Local Edit")
    }

    func testQueuedHostUploadReusesLatestReservationAcrossFailureAndAcknowledgement() async throws {
        let original = HostConfig(displayName: "Acknowledged", address: "original.example")
        let firstEdit = HostConfig(id: original.id, displayName: "A", address: original.address)
        let latestEdit = HostConfig(id: original.id, displayName: "B", address: original.address)
        let fixture = makeServiceFixture(hosts: [original], failingUploadAttempts: [2])
        defer { fixture.cleanup() }
        await fixture.service.setEnabled(true, hosts: [original])
        await fixture.boundary.resetUploads()

        let firstQueuedAt = Date().addingTimeInterval(3_600)
        let latestQueuedAt = firstQueuedAt.addingTimeInterval(-60)
        // Both app callers reserve immediately after saving, before their
        // upload task waits for earlier work. Replay the resulting FIFO calls
        // after B has already reserved, with the clock rolled back meanwhile.
        try fixture.hostStore.save(SharedHostStoreState(hosts: [firstEdit]))
        await fixture.service.reserveHostEdits([firstEdit], modifiedAt: firstQueuedAt)
        try fixture.hostStore.save(SharedHostStoreState(hosts: [latestEdit]))
        await fixture.service.reserveHostEdits([latestEdit], modifiedAt: latestQueuedAt)
        let beforeUploads = CloudSyncHostVersionRegistry(suiteName: fixture.suiteName)
        let reservedTimestampValue = await beforeUploads.conflictModifiedAt(for: original.id)
        let reservedTimestamp = try XCTUnwrap(reservedTimestampValue)
        let acknowledgedBeforeUpload = await beforeUploads.config(for: original.id)
        let attemptsAfterReservation = await fixture.boundary.uploadAttemptCount()
        XCTAssertEqual(acknowledgedBeforeUpload, original, "reservation must not acknowledge B")
        XCTAssertEqual(attemptsAfterReservation, 1, "reservation must not send a record")

        let staleSkipped = await fixture.service.uploadHosts([firstEdit], modifiedAt: firstQueuedAt)
        let attemptsAfterStaleCapture = await fixture.boundary.uploadAttemptCount()
        XCTAssertTrue(staleSkipped)
        XCTAssertEqual(attemptsAfterStaleCapture, 1, "A must not upload above B's reserved timestamp")
        let firstAttempt = await fixture.service.uploadHosts([latestEdit], modifiedAt: latestQueuedAt)
        XCTAssertFalse(firstAttempt)
        let afterFailure = CloudSyncHostVersionRegistry(suiteName: fixture.suiteName)
        let acknowledgedAfterFailure = await afterFailure.config(for: original.id)
        XCTAssertEqual(acknowledgedAfterFailure, original)
        let staleAfterFailure = await fixture.service.uploadHosts([firstEdit], modifiedAt: firstQueuedAt)
        XCTAssertTrue(staleAfterFailure)
        // The already-enabled path retries through uploadHosts with a fresh
        // Date, while the reservation must retain its original queue time.
        await fixture.service.setEnabled(true, hosts: [latestEdit])
        let attemptsAfterRetry = await fixture.boundary.uploadAttemptCount()
        XCTAssertEqual(attemptsAfterRetry, 3, "re-enabling active sync must retry the current reserved config")

        let uploaded = await fixture.boundary.uploadedHostVersions()
        XCTAssertEqual(uploaded.map(\.config), [latestEdit])
        XCTAssertEqual(
            try XCTUnwrap(uploaded.first).modifiedAt.timeIntervalSince1970,
            reservedTimestamp.timeIntervalSince1970,
            accuracy: 0.000_001,
            "retry must reuse B's reserved wire timestamp"
        )
        let staleAfterSuccess = await fixture.service.uploadHosts([firstEdit], modifiedAt: firstQueuedAt)
        let finalAttempts = await fixture.boundary.uploadAttemptCount()
        XCTAssertTrue(staleAfterSuccess)
        XCTAssertEqual(finalAttempts, 3, "acknowledging B must not make delayed A eligible again")
        let acknowledged = CloudSyncHostVersionRegistry(suiteName: fixture.suiteName)
        let finalConfig = await acknowledged.config(for: original.id)
        XCTAssertEqual(finalConfig, latestEdit)

        let peer = HostConfig(id: original.id, displayName: "Newer peer", address: original.address)
        let peerRecord = try MonitoredHostRecordMapper.record(
            from: peer, modifiedAt: reservedTimestamp.addingTimeInterval(1)
        )
        let peerAccepted = await fixture.service.applyRemoteChanges(records: [peerRecord])
        XCTAssertTrue(peerAccepted)
        XCTAssertEqual(fixture.hostStore.load().state?.hosts, [peer])
        let staleAfterPeer = await fixture.service.uploadHosts([latestEdit], modifiedAt: latestQueuedAt)
        XCTAssertTrue(staleAfterPeer)
        let attemptsAfterPeer = await fixture.boundary.uploadAttemptCount()
        XCTAssertEqual(attemptsAfterPeer, finalAttempts)
        await fixture.service.setEnabled(false, hosts: [])
        await fixture.boundary.resetUploads()
        await fixture.service.setEnabled(true, hosts: [peer])
        let recoveryUploads = await fixture.boundary.uploadedHostVersions()
        XCTAssertEqual(recoveryUploads.map(\.config), [peer], "re-enabling must republish the accepted current state")
        XCTAssertEqual(
            try XCTUnwrap(recoveryUploads.first).modifiedAt.timeIntervalSince1970,
            reservedTimestamp.addingTimeInterval(1).timeIntervalSince1970,
            accuracy: 0.000_001
        )
        await fixture.service.setEnabled(false, hosts: [])
    }

    func testStartupFetchPreservesNewerReservedLocalEditAfterLostAcknowledgement() async throws {
        let suite = "CloudSyncPendingLocalEditRestart.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let original = HostConfig(displayName: "Accepted", address: "original.example")
        let otherOriginal = HostConfig(displayName: "Other accepted host", address: "other.example")
        var otherPeerEdit = otherOriginal
        otherPeerEdit.displayName = "Eligible peer edit during startup"
        var firstEdit = original
        firstEdit.displayName = "Server save with lost acknowledgement"
        var latestEdit = original
        latestEdit.displayName = "Latest durable local edit"
        let firstHostStore = UserDefaultsSharedHostStore(defaults: defaults, legacyPlatform: .macOS)
        try firstHostStore.save(SharedHostStoreState(hosts: [original, otherOriginal]))
        let firstBoundary = RecordingCloudSyncBoundary(failingUploadAttempts: [2, 3])
        let firstService = PingScopeCloudSyncService(
            historyStore: InMemoryHistoryStore(), hostStore: firstHostStore,
            boundary: firstBoundary, recordBuilder: DefaultCloudSyncRecordBuilder(), registrySuiteName: suite
        )
        await firstService.setEnabled(true, hosts: [original, otherOriginal])

        let firstModifiedAt = Date().addingTimeInterval(3_600)
        let latestModifiedAt = firstModifiedAt.addingTimeInterval(1)
        try firstHostStore.save(SharedHostStoreState(hosts: [firstEdit, otherOriginal]))
        let firstConfirmed = await firstService.uploadHosts([firstEdit], modifiedAt: firstModifiedAt)
        XCTAssertFalse(firstConfirmed)
        try firstHostStore.save(SharedHostStoreState(hosts: [latestEdit, otherOriginal]))
        let latestConfirmed = await firstService.uploadHosts([latestEdit], modifiedAt: latestModifiedAt)
        XCTAssertFalse(latestConfirmed)
        await firstService.setEnabled(false, hosts: [])

        // Recreate both persistence consumers. The server retained the first
        // edit, but the latest local edit was never acknowledged or uploaded.
        let restoredHosts = UserDefaultsSharedHostStore(defaults: defaults, legacyPlatform: .macOS)
        XCTAssertEqual(restoredHosts.load().state?.hosts, [latestEdit, otherOriginal])
        let restoredBoundary = RecordingCloudSyncBoundary(failingUploadAttempts: [])
        let restoredService = PingScopeCloudSyncService(
            historyStore: InMemoryHistoryStore(), hostStore: restoredHosts,
            boundary: restoredBoundary, recordBuilder: DefaultCloudSyncRecordBuilder(), registrySuiteName: suite
        )
        let olderServerRecord = try MonitoredHostRecordMapper.record(from: firstEdit, modifiedAt: firstModifiedAt)
        let eligiblePeerRecord = try MonitoredHostRecordMapper.record(from: otherPeerEdit, modifiedAt: firstModifiedAt)
        await restoredBoundary.setStartHandler { [weak restoredService] in
            guard let restoredService,
                  await restoredService.applyRemoteChanges(records: [olderServerRecord, eligiblePeerRecord]) else {
                throw CloudSyncBoundaryError.remoteApplyFailed
            }
        }

        await restoredService.setEnabled(true, hosts: [latestEdit, otherOriginal])

        let restoredStatus = await restoredService.status()
        XCTAssertEqual(restoredStatus, .idle)
        XCTAssertEqual(restoredHosts.load().state?.hosts, [latestEdit, otherPeerEdit], "startup must apply an eligible peer edit while preserving the newer durable local edit")
        let uploadedVersions = await restoredBoundary.uploadedHostVersions()
        let uploaded = try XCTUnwrap(uploadedVersions.first { $0.config.id == original.id })
        XCTAssertEqual(uploaded.config, latestEdit)
        XCTAssertGreaterThan(uploaded.modifiedAt, latestModifiedAt)
        XCTAssertEqual(uploadedVersions.first { $0.config.id == otherOriginal.id }?.config, otherPeerEdit)

        var newerPeerEdit = original
        newerPeerEdit.displayName = "Newer peer edit"
        let newerRecord = try MonitoredHostRecordMapper.record(
            from: newerPeerEdit, modifiedAt: uploaded.modifiedAt.addingTimeInterval(1)
        )
        let appliedNewer = await restoredService.applyRemoteChanges(records: [newerRecord])
        XCTAssertTrue(appliedNewer)
        XCTAssertEqual(restoredHosts.load().state?.hosts, [newerPeerEdit, otherPeerEdit], "a genuinely newer peer version must still win")
        await restoredService.setEnabled(false, hosts: [])
    }

    func testStartupFetchPreservesNewerLocalEditReservedBehindInFlightUpload() async throws {
        let suite = "CloudSyncQueuedLocalEditRestart.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        }
        let original = HostConfig(displayName: "Accepted", address: "original.example")
        let otherOriginal = HostConfig(displayName: "Other accepted host", address: "other.example")
        var otherPeerEdit = otherOriginal
        otherPeerEdit.displayName = "Eligible peer edit during startup"
        let earlierEdit = HostConfig(id: original.id, displayName: "Earlier upload", address: original.address)
        let peerEdit = HostConfig(id: original.id, displayName: "Peer edit", address: original.address)
        let latestEdit = HostConfig(id: original.id, displayName: "Latest durable local edit", address: original.address)
        let firstHostStore = UserDefaultsSharedHostStore(defaults: defaults, legacyPlatform: .macOS)
        try firstHostStore.save(SharedHostStoreState(hosts: [original, otherOriginal]))
        let firstBoundary = RecordingCloudSyncBoundary(failingUploadAttempts: [2])
        let firstService = PingScopeCloudSyncService(
            historyStore: InMemoryHistoryStore(), hostStore: firstHostStore,
            boundary: firstBoundary, recordBuilder: DefaultCloudSyncRecordBuilder(), registrySuiteName: suite
        )
        addTeardownBlock {
            let stopped = await TimeoutRace.run(.seconds(3)) {
                await firstService.setEnabled(false, hosts: [])
                return true
            }
            guard case .success(true) = stopped else {
                return XCTFail("first service cleanup must finish")
            }
        }
        await firstService.setEnabled(true, hosts: [original, otherOriginal])

        let earlierModifiedAt = Date().addingTimeInterval(3_600)
        let peerModifiedAt = earlierModifiedAt.addingTimeInterval(1)
        let latestModifiedAt = peerModifiedAt.addingTimeInterval(1)
        let uploadGate = DeferredCancellationGate()
        addTeardownBlock { await uploadGate.release() }
        await firstBoundary.setUploadHandler { await uploadGate.run() }
        try firstHostStore.save(SharedHostStoreState(hosts: [earlierEdit, otherOriginal]))
        let earlierUpload = Task {
            await firstService.uploadHosts([earlierEdit], modifiedAt: earlierModifiedAt)
        }
        defer { earlierUpload.cancel() }
        try await waitUntil { await uploadGate.hasStarted() }
        guard await uploadGate.hasStarted() else { return }

        // The app persists C and reserves it before waiting for the earlier
        // upload. The peer's B is newer than that held upload, but older than C.
        try firstHostStore.save(SharedHostStoreState(hosts: [latestEdit, otherOriginal]))
        let reserved = await TimeoutRace.run(.seconds(3)) {
            await firstService.reserveHostEdits([latestEdit], modifiedAt: latestModifiedAt)
            return true
        }
        guard case .success(true) = reserved else {
            return XCTFail("reservation must finish while the earlier upload is held")
        }
        let latestUpload = Task {
            let earlier = await TimeoutRace.run(.seconds(3)) { await earlierUpload.value }
            guard case .success = earlier, !Task.isCancelled else { return false }
            return await firstService.uploadHosts([latestEdit], modifiedAt: latestModifiedAt)
        }
        defer { latestUpload.cancel() }
        let uploadAttempts = await firstBoundary.uploadAttemptCount()
        XCTAssertEqual(uploadAttempts, 2, "reservation must not start a network upload")
        let persistedRegistry = CloudSyncHostVersionRegistry(suiteName: suite)
        let acknowledgedConfig = await persistedRegistry.config(for: original.id)
        XCTAssertEqual(acknowledgedConfig, original, "reservation must not acknowledge the queued local edit")

        // Model quitting while C is still behind the earlier upload. Neither
        // pending edit gets an acknowledgement, and C never reaches uploadHosts.
        latestUpload.cancel()
        let stopped = await TimeoutRace.run(.seconds(3)) {
            await firstService.setEnabled(false, hosts: [])
            return true
        }
        guard case .success(true) = stopped else {
            return XCTFail("stopping must not wait for the held upload")
        }
        await uploadGate.release()
        let earlierOutcome = await TimeoutRace.run(.seconds(3)) { await earlierUpload.value }
        let latestOutcome = await TimeoutRace.run(.seconds(3)) { await latestUpload.value }
        guard case .success(false) = earlierOutcome else {
            return XCTFail("the earlier upload must finish without an acknowledgement")
        }
        guard case .success(false) = latestOutcome else {
            return XCTFail("the cancelled queued upload must finish without sending")
        }

        // Recreate both persistence consumers before the startup fetch of B.
        let restoredHosts = UserDefaultsSharedHostStore(defaults: defaults, legacyPlatform: .macOS)
        XCTAssertEqual(restoredHosts.load().state?.hosts, [latestEdit, otherOriginal])
        let restoredBoundary = RecordingCloudSyncBoundary(failingUploadAttempts: [])
        let restoredService = PingScopeCloudSyncService(
            historyStore: InMemoryHistoryStore(), hostStore: restoredHosts,
            boundary: restoredBoundary, recordBuilder: DefaultCloudSyncRecordBuilder(), registrySuiteName: suite
        )
        addTeardownBlock {
            let stopped = await TimeoutRace.run(.seconds(3)) {
                await restoredService.setEnabled(false, hosts: [])
                return true
            }
            guard case .success(true) = stopped else {
                return XCTFail("restored service cleanup must finish")
            }
        }
        let olderServerRecord = try MonitoredHostRecordMapper.record(from: peerEdit, modifiedAt: peerModifiedAt)
        let eligiblePeerRecord = try MonitoredHostRecordMapper.record(from: otherPeerEdit, modifiedAt: peerModifiedAt)
        await restoredBoundary.setStartHandler { [weak restoredService] in
            guard let restoredService,
                  await restoredService.applyRemoteChanges(records: [olderServerRecord, eligiblePeerRecord]) else {
                throw CloudSyncBoundaryError.remoteApplyFailed
            }
        }

        await restoredService.setEnabled(true, hosts: [latestEdit, otherOriginal])

        let restoredStatus = await restoredService.status()
        XCTAssertEqual(restoredStatus, .idle)
        XCTAssertEqual(restoredHosts.load().state?.hosts, [latestEdit, otherPeerEdit], "startup must apply an eligible peer edit while preserving the newer durable local edit")
        let uploadedVersions = await restoredBoundary.uploadedHostVersions()
        let uploaded = try XCTUnwrap(uploadedVersions.first { $0.config.id == original.id })
        XCTAssertEqual(uploaded.config, latestEdit)
        XCTAssertGreaterThan(uploaded.modifiedAt, latestModifiedAt)
        XCTAssertEqual(uploadedVersions.first { $0.config.id == otherOriginal.id }?.config, otherPeerEdit)

        var newerPeerEdit = original
        newerPeerEdit.displayName = "Newer peer edit"
        let newerRecord = try MonitoredHostRecordMapper.record(
            from: newerPeerEdit, modifiedAt: uploaded.modifiedAt.addingTimeInterval(1)
        )
        let appliedNewer = await restoredService.applyRemoteChanges(records: [newerRecord])
        XCTAssertTrue(appliedNewer)
        XCTAssertEqual(restoredHosts.load().state?.hosts, [newerPeerEdit, otherPeerEdit], "a genuinely newer peer version must still win")
    }

    func testPoisonedFutureRemoteCannotBlockLaterSaneEditOrOverwriteIt() async throws {
        let id = UUID()
        let poisoned = HostConfig(id: id, displayName: "Poison", address: "poison.example")
        let sane = HostConfig(id: id, displayName: "Sane", address: "sane.example")
        let fixture = makeServiceFixture(hosts: [])
        defer { fixture.cleanup() }
        await fixture.service.setEnabled(true, hosts: [])
        await fixture.boundary.resetUploads()

        let poisonedRecord = try MonitoredHostRecordMapper.record(
            from: poisoned,
            modifiedAt: Date().addingTimeInterval(60 * 60 * 24 * 365)
        )
        await fixture.service.applyRemoteChanges(records: [poisonedRecord])
        XCTAssertEqual(fixture.hostStore.load().state?.hosts, [poisoned])

        let saneRecord = try MonitoredHostRecordMapper.record(
            from: sane,
            modifiedAt: Date().addingTimeInterval(400)
        )
        await fixture.service.applyRemoteChanges(records: [saneRecord])
        XCTAssertEqual(
            fixture.hostStore.load().state?.hosts,
            [sane],
            "a later sane remote edit must heal a poisoned timestamp"
        )

        await fixture.service.applyRemoteChanges(records: [poisonedRecord])
        XCTAssertEqual(
            fixture.hostStore.load().state?.hosts,
            [sane],
            "a redelivered poisoned record must not overwrite the sane version"
        )
    }

    func testRejectedExistingHostRedeliveryCannotWinAfterSkewHorizonMoves() async throws {
        let host = HostConfig(displayName: "Local", address: "local.example")
        let poisoned = HostConfig(id: host.id, displayName: "Poisoned", address: "poisoned.example")
        let sane = HostConfig(id: host.id, displayName: "Sane", address: "sane.example")
        let clock = LockedCloudReceiverClock()
        let fixture = makeServiceFixture(hosts: [host], receiverNow: { clock.now() })
        defer { fixture.cleanup() }
        await fixture.service.setEnabled(true, hosts: [host])
        let received = Date()
        clock.set(received)
        let record = try MonitoredHostRecordMapper.record(
            from: poisoned,
            modifiedAt: received.addingTimeInterval(CloudSyncHostVersionRegistry.maximumClockSkew + 1)
        )
        await fixture.service.applyRemoteChanges(records: [record])
        XCTAssertEqual(fixture.hostStore.load().state?.hosts, [host])
        await fixture.service.applyRemoteChanges(records: [
            try MonitoredHostRecordMapper.record(from: sane, modifiedAt: received.addingTimeInterval(0.5))
        ])
        XCTAssertEqual(fixture.hostStore.load().state?.hosts, [sane])

        clock.set(received.addingTimeInterval(2))
        await fixture.service.applyRemoteChanges(records: [record])
        XCTAssertEqual(fixture.hostStore.load().state?.hosts, [sane])
        await fixture.service.setEnabled(false, hosts: [])
    }

    func testNewerFarFutureRemoteEditWinsAfterClockCorrection() async throws {
        let host = HostConfig(id: UUID(), displayName: "Local", address: "local.example")
        let firstRemote = HostConfig(id: host.id, displayName: "Remote 1", address: "one.example")
        let secondRemote = HostConfig(id: host.id, displayName: "Remote 2", address: "two.example")
        let clock = LockedCloudReceiverClock()
        let fixture = makeServiceFixture(hosts: [host], receiverNow: { clock.now() })
        defer { fixture.cleanup() }
        await fixture.service.setEnabled(true, hosts: [host])

        let receivedAt = Date()
        clock.set(receivedAt)
        let rejectedModifiedAt = receivedAt.addingTimeInterval(CloudSyncHostVersionRegistry.maximumClockSkew + 1)
        let rejectedRecord = try MonitoredHostRecordMapper.record(from: firstRemote, modifiedAt: rejectedModifiedAt)
        let rejectedApply = await fixture.service.applyRemoteChanges(records: [rejectedRecord])
        XCTAssertTrue(rejectedApply)
        XCTAssertEqual(fixture.hostStore.load().state?.hosts, [host], "the first wire version is outside the skew horizon")

        // Move the receiver's horizon past both wire versions. The original
        // rejection remains anchored, while the distinct newer edit is sane.
        clock.set(receivedAt.addingTimeInterval(2))
        let repeatedApply = await fixture.service.applyRemoteChanges(records: [rejectedRecord])
        XCTAssertTrue(repeatedApply)
        XCTAssertEqual(fixture.hostStore.load().state?.hosts, [host], "the same rejected timestamp must not become acceptable after clock correction")
        let eligibleModifiedAt = rejectedModifiedAt.addingTimeInterval(0.5)
        let eligibleApply = await fixture.service.applyRemoteChanges(records: [
            try MonitoredHostRecordMapper.record(from: secondRemote, modifiedAt: eligibleModifiedAt)
        ])
        XCTAssertTrue(eligibleApply)
        XCTAssertEqual(
            fixture.hostStore.load().state?.hosts,
            [secondRemote],
            "a distinct peer edit now inside the corrected horizon must not inherit the prior version's rejection"
        )
        await fixture.service.setEnabled(false, hosts: [])
    }

    func testQueuedHostUploadIsRevalidatedAfterWaitingBehindActiveUpload() async throws {
        let host = HostConfig(displayName: "Host", address: "old.example")
        let edited = HostConfig(id: host.id, displayName: "Edited", address: "local.example")
        let remote = HostConfig(id: host.id, displayName: "Remote", address: "remote.example")
        let historyStore = OutboxHistoryStore()
        let boundary = GatedCloudSyncBoundary()
        let hostStore = LockedSharedHostStore(state: SharedHostStoreState(hosts: [host]))
        let suiteName = "CloudSyncQueuedHostRevalidationTests-\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }
        let service = PingScopeCloudSyncService(
            historyStore: historyStore,
            hostStore: hostStore,
            boundary: boundary,
            recordBuilder: DefaultCloudSyncRecordBuilder(),
            registrySuiteName: suiteName
        )
        let syncingStore = CloudSyncingHistoryStore(destination: historyStore, service: service)
        await service.setEnabled(true, hosts: [host])
        try await waitUntil { await boundary.hostUploadBatches().count == 1 }
        await boundary.suspendSampleUploads()

        let sample = PingResult.success(hostID: host.id, latency: .milliseconds(9))
        let append = Task { try await syncingStore.appendAndWait([sample]) }
        try await waitUntil { await boundary.sampleUploadAttemptCount() == 1 }

        let queuedOrder = CloudSyncHostSnapshotOrder()
        let base = Date().addingTimeInterval(60)
        let upload = Task {
            await service.uploadHosts([edited], modifiedAt: base, snapshotOrder: queuedOrder)
        }
        try await Task.sleep(for: .milliseconds(50))
        let remoteRecord = try MonitoredHostRecordMapper.record(
            from: remote,
            modifiedAt: base.addingTimeInterval(10)
        )
        await service.applyRemoteChanges(records: [remoteRecord])
        XCTAssertEqual(hostStore.load().state?.hosts, [remote])

        await boundary.resumeSampleUploads()
        try await append.value
        let uploaded = await upload.value
        XCTAssertTrue(uploaded, "a superseded host upload is a policy skip, not a failure")
        try await waitUntil { await historyStore.unsyncedIDs().isEmpty }

        let hostUploads = await boundary.hostUploadBatches().flatMap { $0 }
        XCTAssertFalse(
            hostUploads.contains { $0.config.address == edited.address },
            "the queued snapshot must be revalidated after the queue wait and not overwrite the accepted remote edit"
        )
        XCTAssertEqual(hostStore.load().state?.hosts, [remote])
        await service.setEnabled(false, hosts: [])
    }

    func testImmediateReenableAfterZonePurgeStartsANewEngine() async throws {
        let host = HostConfig(displayName: "Host", address: "host.example")
        let fixture = makeServiceFixture(hosts: [host], accountIdentifier: "account-A")
        defer { fixture.cleanup() }
        let activation = PingScopeCloudSyncActivationController(service: fixture.service, defaultsSuiteName: fixture.suiteName)
        _ = await activation.setEnabledByUser(true, hosts: [host])
        await fixture.boundary.emitZonePurge()
        let retired = await fixture.service.status()
        XCTAssertEqual(retired, .off)
        let state = await activation.setEnabledByUser(true, hosts: [host])
        let starts = await fixture.boundary.startsAfterPurge
        XCTAssertTrue(state.isEnabled)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: fixture.suiteName))
        XCTAssertTrue(PingScopeCloudSyncPreference.isEnabled(in: defaults))
        let relaunched = PingScopeCloudSyncActivationController(service: fixture.service, defaultsSuiteName: fixture.suiteName)
        let persisted = await relaunched.activatePersisted(hosts: [host])
        XCTAssertTrue(persisted.isEnabled)
        XCTAssertEqual(starts, 1)
        await fixture.service.setEnabled(false, hosts: [])
    }

    func testCloudZoneReasonOnlyRecreatesAppDeletedZones() {
        XCTAssertFalse(PingScopeCKSyncEngineDelegate.requiresConsentAfterDeletion(.deleted))
        XCTAssertTrue(PingScopeCKSyncEngineDelegate.requiresConsentAfterDeletion(.purged))
        XCTAssertTrue(PingScopeCKSyncEngineDelegate.requiresConsentAfterDeletion(.encryptedDataReset))
    }

    func testAccountPurgeDisablesAutomaticSyncWithoutReplayingOrErasingLocalHosts() async throws {
        let host = HostConfig(displayName: "Host", address: "host.example")
        let fixture = makeServiceFixture(hosts: [host], accountIdentifier: "account-A")
        defer { fixture.cleanup() }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: fixture.suiteName))
        let activation = PingScopeCloudSyncActivationController(service: fixture.service, defaultsSuiteName: fixture.suiteName)
        _ = await activation.setEnabledByUser(true, hosts: [host])
        await fixture.boundary.resetUploads()
        await fixture.boundary.emitZonePurge()
        XCTAssertFalse(PingScopeCloudSyncPreference.isEnabled(in: defaults))
        // A startup request can have passed the controller's preference
        // check before the purge, but only reach the service afterwards.
        await fixture.service.setEnabled(true, hosts: [host])
        let starts = await fixture.boundary.startsAfterPurge
        let status = await fixture.service.status()
        XCTAssertEqual(starts, 0)
        XCTAssertEqual(status, .off)
        let state = await activation.activatePersisted(hosts: [host])
        XCTAssertFalse(state.isEnabled)
        let calls = await fixture.boundary.uploadCallCount()
        XCTAssertEqual(calls, 0)
        XCTAssertEqual(fixture.hostStore.load().state?.hosts, [host])
        let optedIn = await activation.setEnabledByUser(true, hosts: [host])
        XCTAssertTrue(optedIn.isEnabled)
        let uploaded = await fixture.boundary.uploadedHostVersions()
        XCTAssertEqual(uploaded.map(\.config), [host])
        await fixture.service.setEnabled(false, hosts: [])
    }

    func testZoneDeletionReplaysLatestHostsAndStopsAfterOptOut() async throws {
        let host = HostConfig(displayName: "Host", address: "host.example")
        let fixture = makeServiceFixture(hosts: [host], accountIdentifier: "account-A")
        defer { fixture.cleanup() }
        await fixture.service.setEnabled(true, hosts: [host])
        await fixture.boundary.resetUploads()
        var edited = host
        edited.address = "current.example"
        try fixture.hostStore.save(SharedHostStoreState(hosts: [edited]))
        await fixture.boundary.emitZoneDeletion()
        try await waitUntil { await fixture.boundary.uploadCallCount() == 1 }
        let replay = await fixture.boundary.uploadedHostVersions()
        XCTAssertEqual(replay.map(\.config), [edited], "a recreated zone needs the latest persisted host list")
        await fixture.service.setEnabled(false, hosts: [])
        await fixture.boundary.emitZoneDeletion()
        let afterOptOut = await fixture.boundary.uploadCallCount()
        XCTAssertEqual(afterOptOut, 1)
    }

    func testConfirmedUploadPreservesLocalRevertToRemoteConfigAfterAdmission() async throws {
        let suite = "CloudSyncHostRevision.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = UserDefaultsSharedHostStore(defaults: defaults, legacyPlatform: .iOS)
        let host = HostConfig(displayName: "Host", address: "host.example")
        let local = HostConfig(id: host.id, displayName: "Queued", address: "local.example")
        let remote = HostConfig(id: host.id, displayName: "Peer", address: "peer.example")
        let boundary = RecordingCloudSyncBoundary(failingUploadAttempts: [])
        let service = PingScopeCloudSyncService(
            historyStore: InMemoryHistoryStore(),
            hostStore: store,
            boundary: boundary,
            recordBuilder: DefaultCloudSyncRecordBuilder(),
            registrySuiteName: suite
        )
        try store.save(SharedHostStoreState(hosts: [host]))
        await service.setEnabled(true, hosts: [host])
        let queued = CloudSyncHostSnapshotOrder()
        try store.save(SharedHostStoreState(hosts: [local]))
        let peerDate = Date().addingTimeInterval(10)
        let record = try MonitoredHostRecordMapper.record(from: remote, modifiedAt: peerDate)
        await service.applyRemoteChanges(records: [record])
        XCTAssertEqual(store.load().state?.hosts, [remote])
        let revision = store.hostRevision(host.id)
        await boundary.setUploadHandler {
            do {
                try store.save(SharedHostStoreState(hosts: [local]))
                try store.save(SharedHostStoreState(hosts: [remote]))
            } catch { XCTFail("failed to record intervening edits: \(error)") }
        }
        let confirmed = await service.uploadHosts(
            [local], modifiedAt: peerDate.addingTimeInterval(10), snapshotOrder: queued
        )
        XCTAssertTrue(confirmed)
        XCTAssertGreaterThan(store.hostRevision(host.id), revision)
        XCTAssertEqual(store.load().state?.hosts, [remote], "the latest local intent must survive confirmation")
        await service.setEnabled(false, hosts: [])
    }

    func testAccountSwitchReuploadsUnchangedHosts() async throws {
        let host = HostConfig(displayName: "Host", address: "host.example")
        let fixture = makeServiceFixture(hosts: [host], accountIdentifier: "account-A")
        defer { fixture.cleanup() }
        await fixture.service.setEnabled(true, hosts: [host])
        let firstUploads = await fixture.boundary.uploadedHostVersions()
        XCTAssertEqual(firstUploads.map(\.config), [host])
        await fixture.boundary.resetUploads()

        await fixture.service.setEnabled(false, hosts: [])
        await fixture.boundary.setAccountIdentifier("account-B")
        await fixture.service.setEnabled(true, hosts: [host])
        let secondUploads = await fixture.boundary.uploadedHostVersions()
        XCTAssertEqual(
            secondUploads.map(\.config),
            [host],
            "hosts confirmed under another iCloud account must upload to the newly signed-in account"
        )
        await fixture.boundary.resetUploads()
        await fixture.service.setEnabled(false, hosts: [])
        await fixture.service.setEnabled(true, hosts: [host])
        let repeatedUploads = await fixture.boundary.uploadedHostVersions()
        XCTAssertTrue(repeatedUploads.isEmpty, "same-account re-enable still skips unchanged hosts")
    }

    func testNoopAcceptedRemoteSnapshotRecordsObservedForLaterRevert() async throws {
        let host = HostConfig(displayName: "Host", address: "old.example")
        let fixture = makeServiceFixture(hosts: [host], accountIdentifier: "account-A")
        defer { fixture.cleanup() }
        await fixture.service.setEnabled(true, hosts: [host])
        await fixture.boundary.resetUploads()

        let remote = HostConfig(id: host.id, displayName: "Remote", address: "remote.example")
        let remoteDate = Date().addingTimeInterval(100)
        let remoteRecord = try MonitoredHostRecordMapper.record(from: remote, modifiedAt: remoteDate)
        await fixture.service.applyRemoteChanges(records: [remoteRecord])
        XCTAssertEqual(fixture.hostStore.load().state?.hosts, [remote])

        // B snapshot captured, then the A revert snapshot.
        let noopOrder = CloudSyncHostSnapshotOrder()
        let revertOrder = CloudSyncHostSnapshotOrder()
        let noopResult = await fixture.service.uploadHosts(
            [remote],
            modifiedAt: remoteDate,
            snapshotOrder: noopOrder
        )
        XCTAssertTrue(noopResult)
        let afterNoop = await fixture.boundary.uploadedHostVersions()
        XCTAssertTrue(afterNoop.isEmpty)

        let revertResult = await fixture.service.uploadHosts(
            [host],
            modifiedAt: remoteDate.addingTimeInterval(20),
            snapshotOrder: revertOrder
        )
        XCTAssertTrue(revertResult)
        let uploaded = await fixture.boundary.uploadedHostVersions()
        XCTAssertEqual(
            uploaded.map(\.config),
            [host],
            "a no-op snapshot for the accepted remote config must record it as observed so a newer revert uploads"
        )
    }

    func testQueuedLocalEditConfirmedUpdatesSharedStoreToWinningVersion() async throws {
        let host = HostConfig(displayName: "Host", address: "old.example")
        let fixture = makeServiceFixture(hosts: [host], accountIdentifier: "account-A")
        defer { fixture.cleanup() }
        await fixture.service.setEnabled(true, hosts: [host])
        await fixture.boundary.resetUploads()

        let localEdit = HostConfig(id: host.id, displayName: "Local", address: "local.example")
        let remote = HostConfig(id: host.id, displayName: "Remote", address: "remote.example")
        try fixture.hostStore.save(SharedHostStoreState(hosts: [localEdit], selectedHostID: localEdit.id))
        let queuedOrder = CloudSyncHostSnapshotOrder()
        let remoteDate = Date().addingTimeInterval(100)
        let remoteRecord = try MonitoredHostRecordMapper.record(from: remote, modifiedAt: remoteDate)
        await fixture.service.applyRemoteChanges(records: [remoteRecord])
        XCTAssertEqual(fixture.hostStore.load().state?.hosts, [remote])

        let uploaded = await fixture.service.uploadHosts(
            [localEdit],
            modifiedAt: remoteDate.addingTimeInterval(20),
            snapshotOrder: queuedOrder
        )
        XCTAssertTrue(uploaded)
        let confirmedUploads = await fixture.boundary.uploadedHostVersions()
        XCTAssertEqual(confirmedUploads.map(\.config), [localEdit])
        XCTAssertEqual(
            fixture.hostStore.load().state?.hosts,
            [localEdit],
            "a confirmed queued local upload must reconcile the shared store that remote acceptance temporarily replaced"
        )
    }

    func testFailedUploadUnderSwitchedAccountClearsOldSkipEvidence() async throws {
        let hostA = HostConfig(displayName: "Host A", address: "a.example")
        let fixture = makeServiceFixture(
            hosts: [hostA],
            failingUploadAttempts: [2],
            accountIdentifier: "account-A"
        )
        defer { fixture.cleanup() }
        await fixture.service.setEnabled(true, hosts: [hostA])
        let firstUploads = await fixture.boundary.uploadedHostVersions()
        XCTAssertEqual(firstUploads.map(\.config), [hostA])
        await fixture.service.setEnabled(false, hosts: [])

        // Account B's fetch replaces the registry config for the same ID; B's
        // initial upload then fails (attempt 2).
        let hostB = HostConfig(id: hostA.id, displayName: "Host B", address: "b.example")
        let remoteRecord = try MonitoredHostRecordMapper.record(
            from: hostB,
            modifiedAt: Date().addingTimeInterval(100)
        )
        await fixture.service.applyRemoteChanges(records: [remoteRecord])
        XCTAssertEqual(fixture.hostStore.load().state?.hosts, [hostB])
        await fixture.boundary.setAccountIdentifier("account-B")
        await fixture.service.setEnabled(true, hosts: [hostB])
        await fixture.service.setEnabled(false, hosts: [])

        await fixture.boundary.resetUploads()
        await fixture.boundary.setAccountIdentifier("account-A")
        await fixture.service.setEnabled(true, hosts: [hostB])
        let restoredUploads = await fixture.boundary.uploadedHostVersions()
        XCTAssertEqual(
            restoredUploads.map(\.config),
            [hostB],
            "old account A evidence must not skip account B configs after B's upload failed"
        )
    }

    func testUnknownAccountIdentifierUploadsUnchangedHostsOnEnable() async throws {
        let host = HostConfig(displayName: "Host", address: "host.example")
        let fixture = makeServiceFixture(hosts: [host])
        defer { fixture.cleanup() }
        await fixture.service.setEnabled(true, hosts: [host])
        await fixture.boundary.resetUploads()
        await fixture.service.setEnabled(false, hosts: [])
        await fixture.service.setEnabled(true, hosts: [host])
        let uploads = await fixture.boundary.uploadedHostVersions()
        XCTAssertEqual(
            uploads.map(\.config),
            [host],
            "an unknown account identity must not skip hosts that may belong to a different account"
        )
    }

    func testReenableSkipsUnchangedAcceptedHostAndPreservesOriginalTimestamp() async throws {
        let host = HostConfig(displayName: "Host", address: "old.example")
        let fixture = makeServiceFixture(hosts: [host], accountIdentifier: "account-A")
        defer { fixture.cleanup() }
        await fixture.service.setEnabled(true, hosts: [host])
        let initialUploads = await fixture.boundary.uploadedHostVersions()
        XCTAssertEqual(initialUploads.map(\.config), [host])
        await fixture.boundary.resetUploads()

        let remote = HostConfig(id: host.id, displayName: "Remote", address: "remote.example")
        let remoteTimestamp = Date().addingTimeInterval(86_400)
        let remoteRecord = try MonitoredHostRecordMapper.record(from: remote, modifiedAt: remoteTimestamp)
        await fixture.service.applyRemoteChanges(records: [remoteRecord])
        XCTAssertEqual(fixture.hostStore.load().state?.hosts, [remote])
        await fixture.boundary.resetUploads()

        await fixture.service.setEnabled(false, hosts: [])
        await fixture.service.setEnabled(true, hosts: [remote])
        let reuploaded = await fixture.boundary.uploadedHostVersions()
        XCTAssertTrue(
            reuploaded.isEmpty,
            "an unchanged accepted host must not be re-uploaded just because sync starts again"
        )

        let older = HostConfig(id: host.id, displayName: "Older", address: "older.example")
        let olderRecord = try MonitoredHostRecordMapper.record(
            from: older,
            modifiedAt: remoteTimestamp.addingTimeInterval(-1_000)
        )
        await fixture.service.applyRemoteChanges(records: [olderRecord])
        XCTAssertEqual(
            fixture.hostStore.load().state?.hosts,
            [remote],
            "the retained original timestamp must keep the newer clamped host version"
        )
    }

    func testConcurrentUnrelatedHostEditDoesNotOverwriteNewerPeerHostVersion() async throws {
        let hostID = UUID()
        let otherID = UUID()
        let originalHost = HostConfig(id: hostID, displayName: "Host", address: "old.example")
        let originalOther = HostConfig(id: otherID, displayName: "Other", address: "other.example")
        let hostEditedOnA = HostConfig(id: hostID, displayName: "Host A", address: "a.example")
        let otherEditedOnB = HostConfig(id: otherID, displayName: "Other B", address: "b.example")
        let baseline = Date().addingTimeInterval(1_000)

        let deviceA = makeServiceFixture(hosts: [originalHost, originalOther])
        let deviceB = makeServiceFixture(hosts: [originalHost, originalOther])
        defer {
            deviceA.cleanup()
            deviceB.cleanup()
        }
        await deviceA.service.setEnabled(true, hosts: [originalHost, originalOther])
        await deviceB.service.setEnabled(true, hosts: [originalHost, originalOther])
        await deviceA.boundary.resetUploads()
        await deviceB.boundary.resetUploads()

        try deviceA.hostStore.save(SharedHostStoreState(hosts: [hostEditedOnA, originalOther]))
        await deviceA.service.uploadHosts(
            [hostEditedOnA, originalOther],
            modifiedAt: baseline.addingTimeInterval(10)
        )
        try deviceB.hostStore.save(SharedHostStoreState(hosts: [originalHost, otherEditedOnB]))
        await deviceB.service.uploadHosts(
            [originalHost, otherEditedOnB],
            modifiedAt: baseline.addingTimeInterval(20)
        )

        let uploadsFromA = await deviceA.boundary.uploadedHostVersions()
        let uploadsFromB = await deviceB.boundary.uploadedHostVersions()
        XCTAssertEqual(uploadsFromA.map(\.config.id), [hostID])
        XCTAssertEqual(uploadsFromB.map(\.config.id), [otherID])

        let hostRecordFromA = try MonitoredHostRecordMapper.record(
            from: hostEditedOnA,
            modifiedAt: baseline.addingTimeInterval(10)
        )
        let otherRecordFromB = try MonitoredHostRecordMapper.record(
            from: otherEditedOnB,
            modifiedAt: baseline.addingTimeInterval(20)
        )
        await deviceA.service.applyRemoteChanges(records: [otherRecordFromB])
        await deviceB.service.applyRemoteChanges(records: [hostRecordFromA])

        let convergedA = try XCTUnwrap(deviceA.hostStore.load().state?.hosts)
        let convergedB = try XCTUnwrap(deviceB.hostStore.load().state?.hosts)
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: convergedA.map { ($0.id, $0) }), [
            hostID: hostEditedOnA,
            otherID: otherEditedOnB
        ])
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: convergedB.map { ($0.id, $0) }), [
            hostID: hostEditedOnA,
            otherID: otherEditedOnB
        ])
    }

    func testEditingOneHostUploadsExactlyOneHostAndDoesNotBumpUnchangedHost() async throws {
        let host = HostConfig(displayName: "Host", address: "old.example")
        let unchanged = HostConfig(displayName: "Unchanged", address: "steady.example")
        let edited = HostConfig(id: host.id, displayName: "Host", address: "new.example")
        let fixture = makeServiceFixture(hosts: [host, unchanged])
        defer { fixture.cleanup() }
        await fixture.service.setEnabled(true, hosts: [host, unchanged])
        await fixture.boundary.resetUploads()

        let editDate = Date().addingTimeInterval(1_000)
        await fixture.service.uploadHosts([edited, unchanged], modifiedAt: editDate)

        let uploaded = await fixture.boundary.uploadedHostVersions()
        XCTAssertEqual(uploaded.count, 1)
        XCTAssertEqual(uploaded.first?.config, edited)
        XCTAssertEqual(uploaded.first?.modifiedAt, editDate)

        await fixture.boundary.resetUploads()
        await fixture.service.uploadHosts([edited, unchanged], modifiedAt: editDate.addingTimeInterval(100))
        let repeatedUploadCount = await fixture.boundary.uploadCallCount()
        XCTAssertEqual(repeatedUploadCount, 0)
    }

    func testSupersededHostUploadIsNonFailureAndPreservesAcceptedRemoteEdit() async throws {
        let host = HostConfig(displayName: "Host", address: "old.example")
        let fixture = makeServiceFixture(hosts: [host])
        defer { fixture.cleanup() }
        await fixture.service.setEnabled(true, hosts: [host])
        await fixture.boundary.resetUploads()

        let queuedOrder = CloudSyncHostSnapshotOrder()
        let remote = HostConfig(id: host.id, displayName: "Remote", address: "remote.example")
        let remoteRecord = try MonitoredHostRecordMapper.record(
            from: remote,
            modifiedAt: Date().addingTimeInterval(1_000)
        )
        await fixture.service.applyRemoteChanges(records: [remoteRecord])

        let queuedLocal = HostConfig(id: host.id, displayName: "Local", address: "local.example")
        let result = await fixture.service.uploadHosts(
            [queuedLocal],
            modifiedAt: Date().addingTimeInterval(-10),
            snapshotOrder: queuedOrder
        )

        XCTAssertTrue(result, "a superseded skip is a policy decision, not a retryable failure")
        let uploadCount = await fixture.boundary.uploadCallCount()
        XCTAssertEqual(uploadCount, 0)
        XCTAssertEqual(fixture.hostStore.load().state?.hosts, [remote])
    }

    func testApplyingRemoteHostChangeDoesNotEchoUpload() async throws {
        let host = HostConfig(displayName: "Host", address: "old.example")
        let remote = HostConfig(id: host.id, displayName: "Remote", address: "remote.example")
        let fixture = makeServiceFixture(hosts: [host])
        defer { fixture.cleanup() }
        await fixture.service.setEnabled(true, hosts: [host])

        let remoteDate = Date().addingTimeInterval(1_000)
        let remoteRecord = try MonitoredHostRecordMapper.record(from: remote, modifiedAt: remoteDate)
        await fixture.service.applyRemoteChanges(records: [remoteRecord])
        await fixture.boundary.resetUploads()

        let appliedHosts = try XCTUnwrap(fixture.hostStore.load().state?.hosts)
        await fixture.service.uploadHosts(appliedHosts, modifiedAt: remoteDate.addingTimeInterval(100))

        let uploadCount = await fixture.boundary.uploadCallCount()
        XCTAssertEqual(appliedHosts, [remote])
        XCTAssertEqual(uploadCount, 0)
    }

    func testAcceptedRemoteHostColorPublishesExactPersistedHostState() async throws {
        let host = HostConfig(displayName: "Host", address: "old.example")
        let peer = HostConfig(displayName: "Peer", address: "peer.example")
        var remote = host
        remote.displayColor = HostDisplayColor(red: 0.18, green: 0.46, blue: 0.79)
        let fixture = makeServiceFixture(hosts: [host, peer])
        let recorder = AcceptedHostStateRecorder()
        defer { fixture.cleanup() }
        await fixture.service.setEnabled(true, hosts: [host, peer])
        await fixture.boundary.resetUploads()
        await fixture.service.setAcceptedHostStateHandler { state in
            await recorder.record(state)
        }
        let remoteRecord = try MonitoredHostRecordMapper.record(
            from: remote,
            modifiedAt: Date().addingTimeInterval(1_000)
        )

        await fixture.service.applyRemoteChanges(records: [remoteRecord])

        let persistedState = try XCTUnwrap(fixture.hostStore.load().state)
        let acceptedStates = await recorder.values()
        XCTAssertEqual(persistedState.hosts, [remote, peer])
        XCTAssertEqual(
            acceptedStates,
            [persistedState],
            "The live app boundary must receive the exact accepted post-save host state."
        )

        var unrelatedPeerEdit = peer
        unrelatedPeerEdit.notifications = .muted
        let locallyEditedState = SharedHostStoreState(hosts: [remote, unrelatedPeerEdit])
        try fixture.hostStore.save(locallyEditedState)
        await fixture.service.uploadHosts(
            locallyEditedState.hosts,
            modifiedAt: Date().addingTimeInterval(2_000)
        )

        let uploadedVersions = await fixture.boundary.uploadedHostVersions()
        XCTAssertEqual(uploadedVersions.map(\.config), [unrelatedPeerEdit])
        XCTAssertEqual(fixture.hostStore.load().state?.hosts.first?.displayColor, remote.displayColor)
    }

    func testTransientBacklogFailureIsRetriedAfterLaterSuccessfulAppend() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("CloudSyncBacklogRetryTests-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: url) }
        let historyStore = SQLiteHistoryStore(url: url)
        let host = HostConfig(displayName: "Host", address: "example.com")
        let fixture = makeServiceFixture(
            hosts: [host],
            historyStore: historyStore,
            failingUploadAttempts: [2]
        )
        defer { fixture.cleanup() }
        let backlog = (0..<3).map { offset in
            PingResult.success(
                hostID: host.id,
                latency: .milliseconds(Double(offset + 1)),
                timestamp: Date(timeIntervalSince1970: Double(1_000 + offset))
            )
        }
        try await historyStore.appendAndWait(backlog)

        await fixture.service.setEnabled(true, hosts: [host])
        var unsynced = try await historyStore.unsyncedSamples(limit: 300)
        XCTAssertEqual(Set(unsynced.map(\.id)), Set(backlog.map(\.id)))

        let later = PingResult.success(
            hostID: host.id,
            latency: .milliseconds(10),
            timestamp: Date(timeIntervalSince1970: 2_000)
        )
        try await historyStore.appendAndWait([later])
        let didUploadLater = await fixture.service.uploadSamples([later])
        XCTAssertTrue(didUploadLater)

        unsynced = try await historyStore.unsyncedSamples(limit: 300)
        XCTAssertEqual(unsynced, [])
    }

    func testDeleteWhileOffThenEnableDoesNotResurrectRemoteHost() async throws {
        let host = HostConfig(displayName: "Deleted", address: "deleted.example")
        let fixture = makeServiceFixture(hosts: [host])
        defer { fixture.cleanup() }
        try fixture.hostStore.save(SharedHostStoreState(hosts: []))

        await fixture.service.deleteHost(id: host.id)
        let remoteRecord = try MonitoredHostRecordMapper.record(from: host, modifiedAt: .now)
        await fixture.service.applyRemoteChanges(records: [remoteRecord])
        await fixture.service.setEnabled(true, hosts: [])

        XCTAssertEqual(fixture.hostStore.load().state?.hosts, [])
        let deletedIDs = await fixture.boundary.uploadedDeletionIDs()
        XCTAssertEqual(deletedIDs, [host.id])
    }

    func testFailedHostDeletionPersistsAndRetriesAfterServiceRecreation() async throws {
        let host = HostConfig(displayName: "Deleted", address: "deleted.example")
        let first = makeServiceFixture(hosts: [host], failingUploadAttempts: [2])
        defer { first.cleanup() }
        await first.service.setEnabled(true, hosts: [host])
        try first.hostStore.save(SharedHostStoreState(hosts: []))

        await first.service.deleteHost(id: host.id)
        let failedDeletionIDs = await first.boundary.uploadedDeletionIDs()
        XCTAssertEqual(failedDeletionIDs, [])

        let second = makeServiceFixture(
            hosts: [],
            hostStore: first.hostStore,
            suiteName: first.suiteName
        )
        let staleRemote = try MonitoredHostRecordMapper.record(from: host, modifiedAt: .now)
        await second.service.applyRemoteChanges(records: [staleRemote])
        await second.service.setEnabled(true, hosts: [])

        XCTAssertEqual(first.hostStore.load().state?.hosts, [])
        let retriedDeletionIDs = await second.boundary.uploadedDeletionIDs()
        XCTAssertEqual(retriedDeletionIDs, [host.id])
    }

    func testConfirmedHostDeletionClearsPendingStateAndVersionTracking() async throws {
        let host = HostConfig(displayName: "Deleted", address: "deleted.example")
        let fixture = makeServiceFixture(hosts: [host])
        defer { fixture.cleanup() }
        await fixture.service.setEnabled(true, hosts: [host])
        await fixture.service.setEnabled(false, hosts: [host])
        try fixture.hostStore.save(SharedHostStoreState(hosts: []))

        await fixture.service.deleteHost(id: host.id)
        await fixture.boundary.resetUploads()
        await fixture.service.setEnabled(true, hosts: [])
        let confirmedDeletionIDs = await fixture.boundary.uploadedDeletionIDs()
        XCTAssertEqual(confirmedDeletionIDs, [host.id])

        await fixture.boundary.resetUploads()
        await fixture.service.setEnabled(false, hosts: [])
        await fixture.service.setEnabled(true, hosts: [])
        let repeatedDeletionIDs = await fixture.boundary.uploadedDeletionIDs()
        XCTAssertEqual(repeatedDeletionIDs, [])

        try fixture.hostStore.save(SharedHostStoreState(hosts: [host]))
        await fixture.service.uploadHosts([host], modifiedAt: Date().addingTimeInterval(1_000))
        let readdedHosts = await fixture.boundary.uploadedHostVersions().map(\.config)
        XCTAssertEqual(readdedHosts, [host])
    }

    func testBatchUnknownItemRetainsEveryHostDeletionUntilConfirmed() async throws {
        let ids = [UUID(), UUID()]
        let fixture = makeServiceFixture(hosts: [], unknownItemUploadAttempts: [1])
        defer { fixture.cleanup() }

        for id in ids { await fixture.service.deleteHost(id: id) }
        await fixture.service.setEnabled(true, hosts: [])
        let initialDeletionIDs = await fixture.boundary.attemptedDeletionIDs()
        XCTAssertEqual(Set(initialDeletionIDs), Set(ids))

        await fixture.boundary.resetUploads()
        await fixture.service.setEnabled(false, hosts: [])
        await fixture.service.setEnabled(true, hosts: [])
        let repeatedDeletionIDs = await fixture.boundary.attemptedDeletionIDs()
        XCTAssertEqual(Set(repeatedDeletionIDs), Set(ids), "a batch error cannot confirm any particular host ID")

        await fixture.boundary.resetUploads()
        await fixture.service.setEnabled(false, hosts: [])
        await fixture.service.setEnabled(true, hosts: [])
        let confirmedDeletionIDs = await fixture.boundary.attemptedDeletionIDs()
        XCTAssertEqual(confirmedDeletionIDs, [], "confirmed deletions need no further retry")
    }

    func testPendingHostDeletionsAreUploadedInOneBatch() async throws {
        let hosts = (0..<4).map {
            HostConfig(displayName: "Deleted \($0)", address: "deleted-\($0).example")
        }
        let fixture = makeServiceFixture(hosts: hosts)
        defer { fixture.cleanup() }
        try fixture.hostStore.save(SharedHostStoreState(hosts: []))

        for host in hosts {
            await fixture.service.deleteHost(id: host.id)
        }
        await fixture.service.setEnabled(true, hosts: [])

        let batches = await fixture.boundary.attemptedDeletionBatches()
        XCTAssertEqual(batches.count, 1)
        XCTAssertEqual(Set(batches[0]), Set(hosts.map(\.id)))
    }
}

private struct ThrowingCloudKitContainerProvider: CloudKitContainerProviding {
    func defaultContainer(for identifier: String) throws -> CKContainer {
        throw CloudSyncBoundaryError.missingContainerEntitlement("iCloud.com.example.Missing")
    }
}

private actor RecordingActivationService: PingScopeCloudSyncControlling {
    private var currentStatus: PingScopeCloudSyncStatus
    private let purgeOnDisable: String?
    private var enableCalls = 0
    private var disableCalls = 0

    init(status: PingScopeCloudSyncStatus, purgeOnDisable: String? = nil) {
        self.purgeOnDisable = purgeOnDisable
        self.currentStatus = status
    }

    func setEnabled(_ enabled: Bool, hosts: [HostConfig]) async {
        if enabled {
            enableCalls += 1
        } else {
            disableCalls += 1
            if let purgeOnDisable, let defaults = UserDefaults(suiteName: purgeOnDisable) {
                PingScopeCloudSyncPreference.recordConsent(false, in: defaults)
            }
        }
    }

    func status() async -> PingScopeCloudSyncStatus { currentStatus }
    func enableCallCount() -> Int { enableCalls }
    func disableCallCount() -> Int { disableCalls }
}

private actor GatedActivationService: PingScopeCloudSyncControlling {
    private var currentStatus: PingScopeCloudSyncStatus = .checkingAccount
    private var enableStarted = false
    private var enableWaiters: [CheckedContinuation<Void, Never>] = []
    private var enableContinuation: CheckedContinuation<Void, Never>?

    func setEnabled(_ enabled: Bool, hosts: [HostConfig]) async {
        guard enabled else {
            currentStatus = .off
            return
        }
        enableStarted = true
        for waiter in enableWaiters { waiter.resume() }
        enableWaiters.removeAll()
        await withCheckedContinuation { continuation in
            enableContinuation = continuation
        }
    }

    func status() async -> PingScopeCloudSyncStatus { currentStatus }

    func waitForEnableCall() async {
        guard !enableStarted else { return }
        await withCheckedContinuation { enableWaiters.append($0) }
    }

    func releaseEnable(with status: PingScopeCloudSyncStatus) {
        currentStatus = status
        enableContinuation?.resume()
        enableContinuation = nil
    }
}

private enum ThrowingAvailabilityCloudSyncBoundaryError: Error {
    case missingContainerEntitlement
}

private actor ThrowingAvailabilityCloudSyncBoundary: CloudSyncEngineBoundary {
    private var starts = 0
    private var availabilityCalls = 0

    func accountAvailability() async throws -> CloudSyncAccountAvailability {
        availabilityCalls += 1
        throw ThrowingAvailabilityCloudSyncBoundaryError.missingContainerEntitlement
    }

    func start() async throws {
        starts += 1
    }

    func stop() async {}

    func upload(
        records: [CKRecord],
        deletions: [CKRecord.ID]
    ) async throws -> CloudSyncUploadConfirmation {
        CloudSyncUploadConfirmation(confirming: records, deletions: deletions)
    }

    func startCallCount() -> Int { starts }
    func accountAvailabilityCallCount() -> Int { availabilityCalls }
}

private struct CloudSyncServiceFixture {
    let service: PingScopeCloudSyncService
    let boundary: RecordingCloudSyncBoundary
    let hostStore: LockedSharedHostStore
    let suiteName: String

    func cleanup() {
        UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
    }
}

private func makeServiceFixture(
    hosts: [HostConfig],
    historyStore: any PingHistoryStore = InMemoryHistoryStore(),
    failingUploadAttempts: Set<Int> = [],
    unknownItemUploadAttempts: Set<Int> = [],
    hostStore suppliedHostStore: LockedSharedHostStore? = nil,
    suiteName suppliedSuiteName: String? = nil,
    receiverNow: @escaping @Sendable () -> Date = { Date() },
    accountIdentifier: String? = nil
) -> CloudSyncServiceFixture {
    let suiteName = suppliedSuiteName ?? "CloudSyncServiceTests-\(UUID().uuidString)"
    let hostStore = suppliedHostStore ?? LockedSharedHostStore(state: SharedHostStoreState(hosts: hosts))
    let boundary = RecordingCloudSyncBoundary(
        failingUploadAttempts: failingUploadAttempts,
        unknownItemUploadAttempts: unknownItemUploadAttempts,
        accountIdentifier: accountIdentifier
    )
    let service = PingScopeCloudSyncService(
        historyStore: historyStore,
        hostStore: hostStore,
        boundary: boundary,
        recordBuilder: DefaultCloudSyncRecordBuilder(),
        registrySuiteName: suiteName,
        receiverNow: receiverNow
    )
    return CloudSyncServiceFixture(
        service: service,
        boundary: boundary,
        hostStore: hostStore,
        suiteName: suiteName
    )
}

private final class LockedCloudReceiverClock: @unchecked Sendable {
    private let lock = NSLock()
    private var date = Date()

    func now() -> Date { lock.withLock { date } }
    func set(_ date: Date) { lock.withLock { self.date = date } }
}

// These fixtures simulate persistence and injected failures only. Tests of
// concurrent edits and revisions use the production UserDefaults store.
protocol CloudSyncFixtureHostStoring: SharedHostStoring {}

extension CloudSyncFixtureHostStoring {
    func revision() -> UInt64 { 0 }
    func hostRevision(_ id: UUID) -> UInt64 { 0 }

    func save(_ state: SharedHostStoreState, ifHostListMatches expectedHosts: [HostConfig]) throws -> Bool {
        let currentHosts = load().state.map { HostConfig.sanitizedHosts($0.hosts) } ?? []
        guard currentHosts == HostConfig.sanitizedHosts(expectedHosts) else { return false }
        try save(state)
        return true
    }

    func save(
        _ state: SharedHostStoreState,
        ifHostListMatches expectedHosts: [HostConfig],
        matchingRevision expectedRevision: UInt64
    ) throws -> Bool {
        guard revision() == expectedRevision else { return false }
        return try save(state, ifHostListMatches: expectedHosts)
    }
}

private final class LockedSharedHostStore: CloudSyncFixtureHostStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var state: SharedHostStoreState
    private var saves = 0

    init(state: SharedHostStoreState) {
        self.state = state
    }

    func load() -> SharedHostStoreLoadResult {
        lock.withLock { SharedHostStoreLoadResult(state: state, source: .shared) }
    }

    func save(_ state: SharedHostStoreState) throws {
        lock.withLock {
            self.state = state
            saves += 1
        }
    }

    func saveCount() -> Int { lock.withLock { saves } }
}

private actor AcceptedHostStateRecorder {
    private var states: [SharedHostStoreState] = []

    func record(_ state: SharedHostStoreState) {
        states.append(state)
    }

    func values() -> [SharedHostStoreState] {
        states
    }
}

private enum FailingSharedHostStoreError: Error {
    case forcedSaveFailure
}

private final class FailingOnceSharedHostStore: CloudSyncFixtureHostStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var state: SharedHostStoreState
    private var saveAttempts = 0

    init(state: SharedHostStoreState) {
        self.state = state
    }

    func load() -> SharedHostStoreLoadResult {
        lock.withLock { SharedHostStoreLoadResult(state: state, source: .shared) }
    }

    func save(_ state: SharedHostStoreState) throws {
        try lock.withLock {
            saveAttempts += 1
            guard saveAttempts > 1 else { throw FailingSharedHostStoreError.forcedSaveFailure }
            self.state = state
        }
    }

    func saveAttemptCount() -> Int { lock.withLock { saveAttempts } }
}

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func increment() { lock.withLock { count += 1 } }
    func value() -> Int { lock.withLock { count } }
}

private actor AsyncCompletionProbe {
    private var finished = false

    func finish() { finished = true }
    func isFinished() -> Bool { finished }
}

private enum OutboxHistoryStoreError: Error {
    case forcedMarkFailure
}

private actor OutboxHistoryStore: PingHistoryStore {
    private var samplesByID: [UUID: PingResult] = [:]
    private var unsyncedOrder: [UUID] = []
    private var remainingMarkFailures: Int
    private let markFailureDelay: Duration?
    private var markAttempts = 0
    private var shouldSuspendNextUnsyncedRead = false
    private var suspendedUnsyncedReads: [CheckedContinuation<Void, Never>] = []
    private var totalSuspendedUnsyncedReads = 0
    private var shouldSuspendNextSuccessfulMark = false
    private var suspendedSuccessfulMarks: [CheckedContinuation<Void, Never>] = []
    private var totalSuspendedSuccessfulMarks = 0

    init(markFailures: Int = 0, markFailureDelay: Duration? = nil) {
        self.remainingMarkFailures = markFailures
        self.markFailureDelay = markFailureDelay
    }

    func append(_ result: PingResult) async { appendLocally([result]) }
    func append(_ results: [PingResult]) async { appendLocally(results) }
    func appendAndWait(_ results: [PingResult]) async throws { appendLocally(results) }

    func unsyncedSamples(limit: Int) async throws -> [PingResult] {
        let snapshot = unsyncedOrder.prefix(limit).compactMap { samplesByID[$0] }
        if shouldSuspendNextUnsyncedRead {
            shouldSuspendNextUnsyncedRead = false
            totalSuspendedUnsyncedReads += 1
            await withCheckedContinuation { continuation in
                suspendedUnsyncedReads.append(continuation)
            }
        }
        return snapshot
    }

    func markSamplesSynced(ids: [UUID]) async throws {
        markAttempts += 1
        if remainingMarkFailures > 0 {
            remainingMarkFailures -= 1
            if let markFailureDelay {
                try await Task.sleep(for: markFailureDelay)
            }
            throw OutboxHistoryStoreError.forcedMarkFailure
        }
        let confirmed = Set(ids)
        unsyncedOrder.removeAll { confirmed.contains($0) }
        if shouldSuspendNextSuccessfulMark {
            shouldSuspendNextSuccessfulMark = false
            totalSuspendedSuccessfulMarks += 1
            await withCheckedContinuation { continuation in
                suspendedSuccessfulMarks.append(continuation)
            }
        }
    }

    func samples(hostID: UUID, since: Date, limit: Int) async -> [PingResult] { [] }
    func latestSamples(hostID: UUID, since: Date, limit: Int) async -> [PingResult] { [] }
    func prune(olderThan cutoff: Date) async {}
    func deleteAll() async {}

    func unsyncedIDs() -> [UUID] { unsyncedOrder }
    func markAttemptCount() -> Int { markAttempts }
    func suspendedUnsyncedReadCount() -> Int { totalSuspendedUnsyncedReads }
    func suspendedSuccessfulMarkCount() -> Int { totalSuspendedSuccessfulMarks }

    func suspendNextUnsyncedRead() { shouldSuspendNextUnsyncedRead = true }
    func suspendNextSuccessfulMarkAfterMutation() { shouldSuspendNextSuccessfulMark = true }
    func failNextMarkAttempts(_ count: Int) { remainingMarkFailures = count }

    func resumeUnsyncedReads() {
        let continuations = suspendedUnsyncedReads
        suspendedUnsyncedReads.removeAll()
        for continuation in continuations { continuation.resume() }
    }

    func resumeSuccessfulMarks() {
        let continuations = suspendedSuccessfulMarks
        suspendedSuccessfulMarks.removeAll()
        for continuation in continuations { continuation.resume() }
    }

    private func appendLocally(_ results: [PingResult]) {
        for result in results {
            if samplesByID.updateValue(result, forKey: result.id) == nil {
                unsyncedOrder.append(result.id)
            }
        }
    }
}

private actor GatedCloudSyncBoundary: CloudSyncEngineBoundary {
    private var shouldSuspendSampleUploads = false
    private var suspendedUploads: [CheckedContinuation<Void, Never>] = []
    private var sampleAttempts = 0
    private var sampleBatches: [[UUID]] = []
    private var hostBatches: [[CloudSyncHostVersion]] = []
    private var activeSampleUploads = 0
    private var maximumActiveSampleUploads = 0
    private var failedSampleSaveIDs: Set<UUID> = []
    private var shouldSuspendStops = false
    private var suspendedStops: [CheckedContinuation<Void, Never>] = []
    private var stopAttempts = 0

    func accountAvailability() async -> CloudSyncAccountAvailability { .privateAccount }
    func start() async throws {}
    func stop() async {
        stopAttempts += 1
        resumeSampleUploads()
        if shouldSuspendStops {
            await withCheckedContinuation { continuation in
                suspendedStops.append(continuation)
            }
        }
    }

    func upload(
        records: [CKRecord],
        deletions: [CKRecord.ID]
    ) async throws -> CloudSyncUploadConfirmation {
        let sampleIDs = records
            .filter { $0.recordType == PingScopeCloudKitModel.RecordType.pingSample }
            .compactMap { UUID(uuidString: $0.recordID.recordName) }
        guard !sampleIDs.isEmpty else {
            let hostVersions = records.compactMap { record -> CloudSyncHostVersion? in
                guard record.recordType == PingScopeCloudKitModel.RecordType.monitoredHost,
                      let mapped = MonitoredHostRecordMapper.monitoredHost(from: record) else { return nil }
                return CloudSyncHostVersion(config: mapped.config, modifiedAt: mapped.modifiedAt)
            }
            if !hostVersions.isEmpty {
                hostBatches.append(hostVersions)
            }
            return CloudSyncUploadConfirmation(confirming: records, deletions: deletions)
        }
        sampleAttempts += 1
        activeSampleUploads += 1
        maximumActiveSampleUploads = max(maximumActiveSampleUploads, activeSampleUploads)
        if shouldSuspendSampleUploads {
            await withCheckedContinuation { continuation in
                suspendedUploads.append(continuation)
            }
        }
        sampleBatches.append(sampleIDs)
        activeSampleUploads -= 1
        let failedRecordIDs = Set(records.compactMap { record -> CKRecord.ID? in
            guard let id = UUID(uuidString: record.recordID.recordName),
                  failedSampleSaveIDs.contains(id) else { return nil }
            return record.recordID
        })
        let requestedRecordIDs = Set(records.map(\.recordID) + deletions)
        return CloudSyncUploadConfirmation(
            requestedRecordIDs: requestedRecordIDs,
            confirmedRecordIDs: requestedRecordIDs.subtracting(failedRecordIDs),
            failedRecordSaveErrors: Dictionary(uniqueKeysWithValues: failedRecordIDs.map {
                ($0, CKError(.networkFailure))
            })
        )
    }

    func suspendSampleUploads() { shouldSuspendSampleUploads = true }
    func failSampleSaves(ids: Set<UUID>) { failedSampleSaveIDs = ids }
    func suspendStops() { shouldSuspendStops = true }

    func resumeSampleUploads() {
        shouldSuspendSampleUploads = false
        let continuations = suspendedUploads
        suspendedUploads.removeAll()
        for continuation in continuations { continuation.resume() }
    }

    func resumeStops() {
        shouldSuspendStops = false
        let continuations = suspendedStops
        suspendedStops.removeAll()
        for continuation in continuations { continuation.resume() }
    }

    func sampleUploadAttemptCount() -> Int { sampleAttempts }
    func sampleUploadBatches() -> [[UUID]] { sampleBatches }
    func hostUploadBatches() -> [[CloudSyncHostVersion]] { hostBatches }
    func maximumConcurrentSampleUploads() -> Int { maximumActiveSampleUploads }
    func stopAttemptCount() -> Int { stopAttempts }
}

private func waitUntil(
    timeout: Duration = .seconds(2),
    condition: @escaping @Sendable () async -> Bool
) async throws {
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: timeout)
    while !(await condition()) {
        guard clock.now < deadline else {
            XCTFail("Timed out waiting for asynchronous condition")
            return
        }
        try await Task.sleep(for: .milliseconds(5))
    }
}

private actor InMemoryHistoryStore: PingHistoryStore {
    func append(_ result: PingResult) async {}
    func samples(hostID: UUID, since: Date, limit: Int) async -> [PingResult] { [] }
    func latestSamples(hostID: UUID, since: Date, limit: Int) async -> [PingResult] { [] }
    func prune(olderThan cutoff: Date) async {}
    func deleteAll() async {}
}

private enum RecordingCloudSyncBoundaryError: Error {
    case transient
}

private actor RecordingCloudSyncBoundary: CloudSyncEngineBoundary {
    private let failingUploadAttempts: Set<Int>
    private let unknownItemUploadAttempts: Set<Int>
    private var accountIdentifierValue: String?
    private var zonePurgeHandler: (@Sendable () async -> Void)?
    func setZonePurgeHandler(_ handler: (@Sendable () async -> Void)?) async { zonePurgeHandler = handler }
    private(set) var startsAfterPurge = 0
    private var purged = false
    func emitZonePurge() async {
        purged = true
        await zonePurgeHandler?()
    }
    private var zoneDeletionHandler: (@Sendable () async -> Void)?
    private var attemptCount = 0
    private var successfulUploads: [[CKRecord]] = []
    private var successfulDeletions: [[CKRecord.ID]] = []
    private var attemptedDeletions: [[CKRecord.ID]] = []
    private var startHandler: (@Sendable () async throws -> Void)?
    private var uploadHandler: (@Sendable () async -> Void)?

    init(
        failingUploadAttempts: Set<Int>,
        unknownItemUploadAttempts: Set<Int> = [],
        accountIdentifier: String? = nil
    ) {
        self.failingUploadAttempts = failingUploadAttempts
        self.unknownItemUploadAttempts = unknownItemUploadAttempts
        self.accountIdentifierValue = accountIdentifier
    }

    func accountAvailability() async -> CloudSyncAccountAvailability { .privateAccount }
    func accountIdentifier() async -> String? { accountIdentifierValue }
    func setAccountIdentifier(_ identifier: String?) { accountIdentifierValue = identifier }
    func setZoneDeletionHandler(_ handler: (@Sendable () async -> Void)?) async { zoneDeletionHandler = handler }
    func emitZoneDeletion() async { await zoneDeletionHandler?() }
    func start() async throws {
        if purged { startsAfterPurge += 1 }
        try await startHandler?()
    }
    func stop() async {}

    func setStartHandler(_ handler: @escaping @Sendable () async throws -> Void) {
        startHandler = handler
    }

    func setUploadHandler(_ handler: @escaping @Sendable () async -> Void) {
        uploadHandler = handler
    }

    func upload(
        records: [CKRecord],
        deletions: [CKRecord.ID]
    ) async throws -> CloudSyncUploadConfirmation {
        attemptCount += 1
        attemptedDeletions.append(deletions)
        await uploadHandler?()
        if failingUploadAttempts.contains(attemptCount) {
            throw RecordingCloudSyncBoundaryError.transient
        }
        if unknownItemUploadAttempts.contains(attemptCount) {
            throw CKError(.unknownItem)
        }
        successfulUploads.append(records)
        successfulDeletions.append(deletions)
        return CloudSyncUploadConfirmation(confirming: records, deletions: deletions)
    }

    func resetUploads() {
        successfulUploads.removeAll()
        successfulDeletions.removeAll()
        attemptedDeletions.removeAll()
    }

    func uploadCallCount() -> Int { successfulUploads.count }
    func uploadAttemptCount() -> Int { attemptCount }

    func uploadedHostVersions() -> [CloudSyncHostVersion] {
        successfulUploads.flatMap { records in
            records.compactMap(MonitoredHostRecordMapper.monitoredHost(from:)).map {
                CloudSyncHostVersion(config: $0.config, modifiedAt: $0.modifiedAt)
            }
        }
    }

    func uploadedDeletionIDs() -> [UUID] {
        successfulDeletions.flatMap { $0 }.compactMap { UUID(uuidString: $0.recordName) }
    }

    func attemptedDeletionIDs() -> [UUID] {
        attemptedDeletions.flatMap { $0 }.compactMap { UUID(uuidString: $0.recordName) }
    }

    func attemptedDeletionBatches() -> [[UUID]] {
        attemptedDeletions.map { batch in
            batch.compactMap { UUID(uuidString: $0.recordName) }
        }.filter { !$0.isEmpty }
    }
}

private enum AccountChangingCloudSyncBoundaryError: Error {
    case inactive
}

private final class WeakCloudSyncDelegateReference {
    weak var value: PingScopeCKSyncEngineDelegate?

    init(_ value: PingScopeCKSyncEngineDelegate?) {
        self.value = value
    }
}

private final class DeferredCancellationLifetimeToken: @unchecked Sendable {}

private final class WeakDeferredCancellationLifetimeToken {
    weak var value: DeferredCancellationLifetimeToken?

    init(_ value: DeferredCancellationLifetimeToken?) {
        self.value = value
    }
}

private actor AccountChangeInvocationProbe {
    private var returned = false

    func recordReturn() {
        returned = true
    }

    func hasReturned() -> Bool {
        returned
    }
}

private actor ConsecutiveAccountRecoveryGate {
    private var count = 0
    private var firstRecoveryStartedContinuations: [CheckedContinuation<Void, Never>] = []
    private var firstRecoveryReleaseContinuation: CheckedContinuation<Void, Never>?

    func handleRecovery() async {
        count += 1
        guard count == 1 else { return }
        let continuations = firstRecoveryStartedContinuations
        firstRecoveryStartedContinuations.removeAll(keepingCapacity: false)
        continuations.forEach { $0.resume() }
        await withCheckedContinuation { continuation in
            firstRecoveryReleaseContinuation = continuation
        }
    }

    func waitUntilFirstRecoveryStarted() async {
        guard count == 0 else { return }
        await withCheckedContinuation { continuation in
            firstRecoveryStartedContinuations.append(continuation)
        }
    }

    func releaseFirstRecovery() {
        firstRecoveryReleaseContinuation?.resume()
        firstRecoveryReleaseContinuation = nil
    }

    func recoveryCount() -> Int { count }
}

private final class InertCloudKitSyncEngineStorage: @unchecked Sendable {}

private func inertCloudKitSyncEngineArgument() -> CKSyncEngine {
    // CKSyncEngine initialization requires a CloudKit-entitled test process.
    // Account-change handling only forwards this reference to the injected
    // cancellation edge, so an inert class reference is sufficient in SwiftPM.
    unsafeBitCast(InertCloudKitSyncEngineStorage(), to: CKSyncEngine.self)
}

private func cloudKitAccountChangeEvent(
    _ changeType: CKSyncEngine.Event.AccountChange.ChangeType
) -> CKSyncEngine.Event {
    // Apple exposes AccountChange.changeType but no public payload initializer.
    // Fail loudly if a future SDK changes its current single-field layout.
    precondition(
        MemoryLayout.size(ofValue: changeType)
            == MemoryLayout<CKSyncEngine.Event.AccountChange>.size
            && MemoryLayout.stride(ofValue: changeType)
            == MemoryLayout<CKSyncEngine.Event.AccountChange>.stride
            && MemoryLayout.alignment(ofValue: changeType)
            == MemoryLayout<CKSyncEngine.Event.AccountChange>.alignment
    )
    return .accountChange(
        unsafeBitCast(changeType, to: CKSyncEngine.Event.AccountChange.self)
    )
}

private enum CloudKitDelegateTaskContext {
    @TaskLocal static var isActive = false
}

private actor CloudKitDelegateTaskContextProbe {
    private var inheritedDelegateContexts: [Bool] = []

    func record(inheritedDelegateContext: Bool) {
        inheritedDelegateContexts.append(inheritedDelegateContext)
    }

    func invocationCount() -> Int { inheritedDelegateContexts.count }
    func inheritedContexts() -> [Bool] { inheritedDelegateContexts }
}

private actor DeferredCancellationGate {
    private var isStarted = false
    private var isReleased = false
    private var startedContinuations: [CheckedContinuation<Void, Never>] = []
    private var releaseContinuation: CheckedContinuation<Void, Never>?

    func run() async {
        isStarted = true
        let continuations = startedContinuations
        startedContinuations.removeAll(keepingCapacity: false)
        for continuation in continuations {
            continuation.resume()
        }
        guard !isReleased else { return }
        await withCheckedContinuation { continuation in
            releaseContinuation = continuation
        }
    }

    func waitUntilStarted() async {
        guard !isStarted else { return }
        await withCheckedContinuation { continuation in
            startedContinuations.append(continuation)
        }
    }

    func hasStarted() -> Bool {
        isStarted
    }

    func release() {
        isReleased = true
        releaseContinuation?.resume()
        releaseContinuation = nil
    }
}

private actor AccountChangingCloudSyncBoundary: CloudSyncEngineBoundary {
    private var availability: CloudSyncAccountAvailability
    private var isActive = false
    private var accountChangeHandler: (@concurrent @Sendable () async -> Void)?
    private var startCount = 0
    private var stopCount = 0
    private var uploadedRecordCount = 0

    init(availability: CloudSyncAccountAvailability) {
        self.availability = availability
    }

    func setAccountChangeHandler(_ handler: (@concurrent @Sendable () async -> Void)?) {
        accountChangeHandler = handler
    }

    func emitAccountChange(availability: CloudSyncAccountAvailability) async {
        self.availability = availability
        isActive = false
        await accountChangeHandler?()
    }

    func accountAvailability() async -> CloudSyncAccountAvailability {
        availability
    }

    func start() async throws {
        startCount += 1
        isActive = true
    }

    func stop() async {
        stopCount += 1
        isActive = false
    }

    func upload(
        records: [CKRecord],
        deletions: [CKRecord.ID]
    ) async throws -> CloudSyncUploadConfirmation {
        guard isActive else { throw AccountChangingCloudSyncBoundaryError.inactive }
        uploadedRecordCount += records.count
        return CloudSyncUploadConfirmation(confirming: records, deletions: deletions)
    }

    func stats() -> (startCount: Int, stopCount: Int, uploadedRecordCount: Int) {
        (startCount, stopCount, uploadedRecordCount)
    }
}

private struct RecoveryRetirementObservingBoundary: CloudSyncEngineBoundary {
    let boundary: CKSyncEngineBoundary
    let recoveryFinished: AsyncFirstResult<Bool>

    func accountAvailability() async throws -> CloudSyncAccountAvailability {
        try await boundary.accountAvailability()
    }

    func setAccountChangeHandler(_ handler: (@concurrent @Sendable () async -> Void)?) async {
        guard let handler else {
            await boundary.setAccountChangeHandler(nil)
            return
        }
        await boundary.setAccountChangeHandler { [recoveryFinished] in
            await handler()
            await recoveryFinished.finish(true)
        }
    }

    func start() async throws { try await boundary.start() }
    func stop() async { await boundary.stop() }

    func upload(
        records: [CKRecord],
        deletions: [CKRecord.ID]
    ) async throws -> CloudSyncUploadConfirmation {
        try await boundary.upload(records: records, deletions: deletions)
    }
}

private struct RealBoundaryFixture {
    let boundary: CKSyncEngineBoundary
    let host: RecordingCloudKitEngineHost
    let subscriptionID: CKSubscription.ID
    let stateKey: String
}

private func makeRealBoundaryFixture(
    failedRecordSaveIDs: Set<CKRecord.ID> = [],
    stateKey: String = "CloudSyncBoundaryTests-\(UUID().uuidString)",
    onRemoteChanges: @escaping CKSyncEngineBoundary.RemoteChangeHandler = { _, _ in },
    forceCancelTimeout: Duration = .seconds(5),
    cancelSyncEngine: @escaping @Sendable (CKSyncEngine) async -> Void = {
        await $0.cancelOperations()
    }
) -> RealBoundaryFixture {
    let subscriptionID = "PingScope.CloudSync.PrivateDatabase"
    let host = RecordingCloudKitEngineHost(
        failedRecordSaveIDs: failedRecordSaveIDs,
        serializedStateExists: {
            UserDefaults.standard.data(forKey: stateKey) != nil
        }
    )
    let boundary = CKSyncEngineBoundary(
        engineHost: host,
        stateKey: stateKey,
        subscriptionID: subscriptionID,
        onRemoteChanges: onRemoteChanges,
        forceCancelTimeout: forceCancelTimeout,
        cancelSyncEngine: cancelSyncEngine
    )
    return RealBoundaryFixture(
        boundary: boundary,
        host: host,
        subscriptionID: subscriptionID,
        stateKey: stateKey
    )
}

private func assertBoundaryIsInactive(
    _ boundary: CKSyncEngineBoundary,
    file: StaticString = #filePath,
    line: UInt = #line
) async {
    do {
        _ = try await boundary.upload(records: [], deletions: [])
        XCTFail("Expected stopped boundary to reject upload", file: file, line: line)
    } catch {
        // Any thrown error proves the real boundary released its active handle.
    }
}

private enum RecordingCloudKitEngineHostEvent: Equatable, Sendable {
    case prepareResources
    case createEngine(subscriptionID: CKSubscription.ID)
    case addDatabaseChanges
    case addRecordChanges
    case sendChanges
    case fetchChanges
    case cancel
    case release
}

private final class RecordingCloudKitEngineHost: CloudKitEngineHosting, @unchecked Sendable {
    private let failedRecordSaveIDs: Set<CKRecord.ID>
    private let serializedStateExists: @Sendable () -> Bool
    private let lock = NSLock()
    private var recordedEvents: [RecordingCloudKitEngineHostEvent] = []
    private var activeHandles: Set<CloudKitEngineHandle> = []
    private var delegates: [CloudKitEngineHandle: PingScopeCKSyncEngineDelegate] = [:]
    private var pendingSaveIDs: [CloudKitEngineHandle: [CKRecord.ID]] = [:]
    private var accountChangeHandler: (@concurrent @Sendable () async -> Void)?
    private var availability: CloudSyncAccountAvailability = .privateAccount
    private var recordedStatePresenceAtEngineCreation: [Bool] = []
    private var fetchHook: (@Sendable (PingScopeCKSyncEngineDelegate) async -> Void)?
    private var sendHook: (@Sendable (PingScopeCKSyncEngineDelegate) async -> Void)?
    private var cancellationHook: (@Sendable () async -> Void)?
    private var engineConstructionFailures = 0

    init(
        failedRecordSaveIDs: Set<CKRecord.ID> = [],
        serializedStateExists: @escaping @Sendable () -> Bool = { false }
    ) {
        self.failedRecordSaveIDs = failedRecordSaveIDs
        self.serializedStateExists = serializedStateExists
    }

    func prepareResources() {
        lock.withLock {
            recordedEvents.append(.prepareResources)
        }
    }

    func accountAvailability() async -> CloudSyncAccountAvailability {
        lock.withLock { availability }
    }

    func setAccountChangeHandler(_ handler: (@concurrent @Sendable () async -> Void)?) {
        lock.withLock { accountChangeHandler = handler }
    }

    func emitAccountChange(availability: CloudSyncAccountAvailability) async {
        let handler = lock.withLock {
            self.availability = availability
            return accountChangeHandler
        }
        await handler?()
    }

    func setAvailability(_ availability: CloudSyncAccountAvailability) {
        lock.withLock { self.availability = availability }
    }

    func createEngine(
        stateSerialization: CKSyncEngine.State.Serialization?,
        delegate: any CKSyncEngineDelegate,
        subscriptionID: CKSubscription.ID
    ) throws -> CloudKitEngineHandle {
        let handle = CloudKitEngineHandle()
        try lock.withLock {
            if engineConstructionFailures > 0 {
                engineConstructionFailures -= 1
                throw CloudSyncBoundaryError.inactive
            }
            activeHandles.insert(handle)
            delegates[handle] = delegate as? PingScopeCKSyncEngineDelegate
            recordedStatePresenceAtEngineCreation.append(serializedStateExists())
            recordedEvents.append(.createEngine(subscriptionID: subscriptionID))
        }
        return handle
    }

    func failEngineConstruction(times: Int) {
        lock.withLock { engineConstructionFailures = times }
    }

    func addPendingDatabaseChanges(
        _ changes: [CKSyncEngine.PendingDatabaseChange],
        to handle: CloudKitEngineHandle
    ) {
        lock.withLock {
            guard activeHandles.contains(handle) else { return }
            recordedEvents.append(.addDatabaseChanges)
        }
    }

    func addPendingRecordZoneChanges(
        _ changes: [CKSyncEngine.PendingRecordZoneChange],
        to handle: CloudKitEngineHandle
    ) {
        lock.withLock {
            guard activeHandles.contains(handle) else { return }
            pendingSaveIDs[handle, default: []].append(contentsOf: changes.compactMap { change in
                guard case let .saveRecord(id) = change else { return nil }
                return id
            })
            recordedEvents.append(.addRecordChanges)
        }
    }

    func sendChanges(on handle: CloudKitEngineHandle) async throws {
        let outcome = lock.withLock { () -> (PingScopeCKSyncEngineDelegate?, [CKRecord.ID]) in
            guard activeHandles.contains(handle) else { return (nil, []) }
            recordedEvents.append(.sendChanges)
            let ids = pendingSaveIDs.removeValue(forKey: handle) ?? []
            return (delegates[handle], ids)
        }
        if let delegate = outcome.0, !outcome.1.isEmpty {
            let failedIDs = outcome.1.filter(failedRecordSaveIDs.contains)
            await delegate.recordSaveResultsForTesting(
                savedRecordIDs: outcome.1.filter { !failedRecordSaveIDs.contains($0) },
                failures: Dictionary(uniqueKeysWithValues: failedIDs.map {
                    ($0, CKError(.networkFailure))
                })
            )
        }
        if let delegate = outcome.0, let hook = lock.withLock({ sendHook }) {
            await hook(delegate)
        }
    }

    func setSendHook(_ hook: @escaping @Sendable (PingScopeCKSyncEngineDelegate) async -> Void) {
        lock.withLock { sendHook = hook }
    }

    func fetchChanges(on handle: CloudKitEngineHandle) async throws {
        let work = lock.withLock { () -> (PingScopeCKSyncEngineDelegate?, (@Sendable (PingScopeCKSyncEngineDelegate) async -> Void)?) in
            guard activeHandles.contains(handle) else { return (nil, nil) }
            recordedEvents.append(.fetchChanges)
            return (delegates[handle], fetchHook)
        }
        if let delegate = work.0, let hook = work.1 { await hook(delegate) }
    }

    func setFetchHook(_ hook: @escaping @Sendable (PingScopeCKSyncEngineDelegate) async -> Void) {
        lock.withLock { fetchHook = hook }
    }

    func setCancellationHook(_ hook: @escaping @Sendable () async -> Void) {
        lock.withLock { cancellationHook = hook }
    }

    func cancelOperations(on handle: CloudKitEngineHandle) async {
        let hook = lock.withLock { () -> (@Sendable () async -> Void)? in
            guard activeHandles.contains(handle) else { return nil }
            recordedEvents.append(.cancel)
            return cancellationHook
        }
        await hook?()
    }

    func releaseEngine(_ handle: CloudKitEngineHandle) {
        lock.withLock {
            guard activeHandles.remove(handle) != nil else { return }
            delegates[handle] = nil
            pendingSaveIDs[handle] = nil
            recordedEvents.append(.release)
        }
    }

    func events() async -> [RecordingCloudKitEngineHostEvent] {
        lock.withLock { recordedEvents }
    }

    func activeHandleCount() async -> Int {
        lock.withLock { activeHandles.count }
    }

    func engineCreationCount() async -> Int {
        lock.withLock {
            recordedEvents.reduce(into: 0) { count, event in
                if case .createEngine = event { count += 1 }
            }
        }
    }

    func releaseCount() async -> Int {
        lock.withLock { recordedEvents.filter { $0 == .release }.count }
    }

    func latestDelegate() async -> PingScopeCKSyncEngineDelegate? {
        lock.withLock { delegates.values.first }
    }

    func statePresenceAtEngineCreation() async -> [Bool] {
        lock.withLock { recordedStatePresenceAtEngineCreation }
    }
}

private actor FakeCloudSyncBoundary: CloudSyncEngineBoundary {
    let availability: CloudSyncAccountAvailability
    private(set) var startCount = 0
    private(set) var stopCount = 0
    private(set) var uploadedRecordCount = 0

    init(availability: CloudSyncAccountAvailability) {
        self.availability = availability
    }

    func accountAvailability() async -> CloudSyncAccountAvailability { availability }
    func start() async throws { startCount += 1 }
    func stop() async {
        stopCount += 1
    }
    func upload(
        records: [CKRecord],
        deletions: [CKRecord.ID]
    ) async throws -> CloudSyncUploadConfirmation {
        uploadedRecordCount += records.count
        return CloudSyncUploadConfirmation(confirming: records, deletions: deletions)
    }

    func stats() -> (
        startCount: Int,
        stopCount: Int,
        uploadedRecordCount: Int
    ) {
        (startCount, stopCount, uploadedRecordCount)
    }
}

private actor CountingCloudSyncRecordBuilder: CloudSyncRecordBuilding {
    private(set) var recordCount = 0

    func sampleRecord(from sample: PingResult) async -> CKRecord {
        recordCount += 1
        return PingSampleRecordMapper.record(from: sample)
    }

    func hostRecord(from host: CloudSyncHostVersion) async throws -> CKRecord {
        recordCount += 1
        return try MonitoredHostRecordMapper.record(from: host.config, modifiedAt: host.modifiedAt)
    }

    func count() -> Int { recordCount }
}

private actor SuspendingCloudSyncBoundary: CloudSyncEngineBoundary {
    private var stops = 0
    private var uploads = 0

    func accountAvailability() async -> CloudSyncAccountAvailability { .privateAccount }
    func start() async throws { try await Task.sleep(for: .milliseconds(50)) }
    func stop() async { stops += 1 }
    func upload(
        records: [CKRecord],
        deletions: [CKRecord.ID]
    ) async throws -> CloudSyncUploadConfirmation {
        uploads += 1
        return CloudSyncUploadConfirmation(confirming: records, deletions: deletions)
    }
    func stopCount() -> Int { stops }
    func uploadCount() -> Int { uploads }
}

private actor GatedInFlightUploadBoundary: CloudSyncEngineBoundary {
    private var availability: CloudSyncAccountAvailability = .privateAccount
    private var accountChangeHandler: (@concurrent @Sendable () async -> Void)?
    private var uploadContinuation: CheckedContinuation<Void, Never>?
    private var uploadStartWaiters: [CheckedContinuation<Void, Never>] = []

    func accountAvailability() async -> CloudSyncAccountAvailability { availability }
    func setAccountChangeHandler(_ handler: (@concurrent @Sendable () async -> Void)?) async {
        accountChangeHandler = handler
    }
    func start() async throws {}
    func stop() async {}

    func upload(
        records: [CKRecord],
        deletions: [CKRecord.ID]
    ) async throws -> CloudSyncUploadConfirmation {
        _ = deletions
        let waiters = uploadStartWaiters
        uploadStartWaiters.removeAll()
        waiters.forEach { $0.resume() }
        await withCheckedContinuation { uploadContinuation = $0 }
        return CloudSyncUploadConfirmation(confirming: records, deletions: deletions)
    }

    func waitForUploadStart() async {
        guard uploadContinuation == nil else { return }
        await withCheckedContinuation { uploadStartWaiters.append($0) }
    }

    func emitAccountChange(availability: CloudSyncAccountAvailability) async {
        self.availability = availability
        let handler = accountChangeHandler
        await handler?()
    }

    func releaseUpload() {
        let continuation = uploadContinuation
        uploadContinuation = nil
        continuation?.resume()
    }
}

private actor LifecycleRecordingBoundary: CloudSyncEngineBoundary {
    private var availability: CloudSyncAccountAvailability = .privateAccount
    private var accountChangeHandler: (@concurrent @Sendable () async -> Void)?
    private var uploads = 0

    func accountAvailability() async -> CloudSyncAccountAvailability { availability }
    func setAccountChangeHandler(_ handler: (@concurrent @Sendable () async -> Void)?) async {
        accountChangeHandler = handler
    }
    func start() async throws {}
    func stop() async {}

    func upload(
        records: [CKRecord],
        deletions: [CKRecord.ID]
    ) async throws -> CloudSyncUploadConfirmation {
        _ = deletions
        uploads += 1
        return CloudSyncUploadConfirmation(confirming: records, deletions: deletions)
    }

    func emitAccountChange(availability: CloudSyncAccountAvailability) async {
        self.availability = availability
        let handler = accountChangeHandler
        await handler?()
    }

    func uploadCount() -> Int { uploads }
}

private actor GatedCloudSyncRecordBuilder: CloudSyncRecordBuilding {
    private var sampleBuildContinuation: CheckedContinuation<Void, Never>?
    private var sampleBuildWaiters: [CheckedContinuation<Void, Never>] = []

    func sampleRecord(from sample: PingResult) async -> CKRecord {
        let waiters = sampleBuildWaiters
        sampleBuildWaiters.removeAll()
        waiters.forEach { $0.resume() }
        await withCheckedContinuation { sampleBuildContinuation = $0 }
        return PingSampleRecordMapper.record(from: sample)
    }

    func hostRecord(from host: CloudSyncHostVersion) async throws -> CKRecord {
        try MonitoredHostRecordMapper.record(from: host.config, modifiedAt: host.modifiedAt)
    }

    func waitForSampleBuildStart() async {
        guard sampleBuildContinuation == nil else { return }
        await withCheckedContinuation { sampleBuildWaiters.append($0) }
    }

    func releaseSampleBuild() {
        let continuation = sampleBuildContinuation
        sampleBuildContinuation = nil
        continuation?.resume()
    }
}

private actor ChainedStopRecordingBoundary: CloudSyncEngineBoundary {
    private var accountChangeHandler: (@concurrent @Sendable () async -> Void)?
    private var handlerCleared = false
    private var handlerClearedAfterStopReturned = false
    private var stopStarted = false
    private var stopReturned = false
    private var stopContinuation: CheckedContinuation<Void, Never>?

    func accountAvailability() async -> CloudSyncAccountAvailability { .privateAccount }

    func setAccountChangeHandler(_ handler: (@concurrent @Sendable () async -> Void)?) async {
        if handler == nil {
            handlerCleared = true
            handlerClearedAfterStopReturned = stopReturned
        }
        accountChangeHandler = handler
    }

    func start() async throws {}

    func stop() async {
        stopStarted = true
        await withCheckedContinuation { continuation in
            stopContinuation = continuation
        }
        stopReturned = true
    }

    func upload(
        records: [CKRecord],
        deletions: [CKRecord.ID]
    ) async throws -> CloudSyncUploadConfirmation {
        _ = deletions
        return CloudSyncUploadConfirmation(confirming: records)
    }

    func emitAccountChange() async {
        let handler = accountChangeHandler
        await handler?()
    }

    func stopHasStarted() -> Bool { stopStarted }

    func releaseStop() {
        let continuation = stopContinuation
        stopContinuation = nil
        continuation?.resume()
    }

    func hasClearedAccountChangeHandler() -> Bool { handlerCleared }

    func clearedAfterStopReturned() -> Bool { handlerClearedAfterStopReturned }
}

private actor GatedLifecycleBoundary: CloudSyncEngineBoundary {
    private var handlerClearContinuation: CheckedContinuation<Void, Never>?
    private var handlerClearWaiters: [CheckedContinuation<Void, Never>] = []
    private var handlerClearStarted = false
    private var handlerClearReleased = false
    private var stopContinuation: CheckedContinuation<Void, Never>?
    private var stopStartWaiters: [CheckedContinuation<Void, Never>] = []
    private var stopStarted = false
    private var stopReleased = false
    private var shouldSuspendHandlerClear = false
    private var shouldSuspendStops = false
    private var running = false

    func accountAvailability() async -> CloudSyncAccountAvailability { .privateAccount }

    func setAccountChangeHandler(_ handler: (@concurrent @Sendable () async -> Void)?) async {
        guard handler == nil, shouldSuspendHandlerClear else { return }
        handlerClearStarted = true
        let waiters = handlerClearWaiters
        handlerClearWaiters.removeAll()
        waiters.forEach { $0.resume() }
        await withCheckedContinuation { continuation in
            if handlerClearReleased {
                continuation.resume()
            } else {
                handlerClearContinuation = continuation
            }
        }
    }

    func start() async throws { running = true }

    func stop() async {
        stopStarted = true
        let waiters = stopStartWaiters
        stopStartWaiters.removeAll()
        waiters.forEach { $0.resume() }
        if shouldSuspendStops {
            await withCheckedContinuation { continuation in
                if stopReleased {
                    continuation.resume()
                } else {
                    stopContinuation = continuation
                }
            }
        }
        running = false
    }

    func upload(
        records: [CKRecord],
        deletions: [CKRecord.ID]
    ) async throws -> CloudSyncUploadConfirmation {
        _ = deletions
        return CloudSyncUploadConfirmation(confirming: records, deletions: deletions)
    }

    func suspendHandlerClear() { shouldSuspendHandlerClear = true }
    func suspendStops() { shouldSuspendStops = true }

    func handlerClearHasStarted() -> Bool { handlerClearStarted }
    func stopHasStarted() -> Bool { stopStarted }

    func releaseHandlerClear() {
        handlerClearReleased = true
        let continuation = handlerClearContinuation
        handlerClearContinuation = nil
        continuation?.resume()
    }

    func releaseStops() {
        shouldSuspendStops = false
        stopReleased = true
        let continuation = stopContinuation
        stopContinuation = nil
        continuation?.resume()
    }

    func isRunning() -> Bool { running }
}

private actor RecoveryCallbackGate {
    private var started = false
    private var startedWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseContinuation: CheckedContinuation<Void, Never>?

    func waitForRelease() async {
        started = true
        let waiters = startedWaiters
        startedWaiters.removeAll()
        waiters.forEach { $0.resume() }
        await withCheckedContinuation { releaseContinuation = $0 }
    }

    func waitUntilStarted() async {
        guard !started else { return }
        await withCheckedContinuation { startedWaiters.append($0) }
    }

    func release() {
        let continuation = releaseContinuation
        releaseContinuation = nil
        continuation?.resume()
    }
}

private actor DisableTeardownGate {
    private var started = false
    private var startedWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseContinuation: CheckedContinuation<Void, Never>?

    func waitForRelease() async {
        started = true
        let waiters = startedWaiters
        startedWaiters.removeAll()
        waiters.forEach { $0.resume() }
        await withCheckedContinuation { releaseContinuation = $0 }
    }

    func waitUntilStarted() async {
        guard !started else { return }
        await withCheckedContinuation { startedWaiters.append($0) }
    }

    func release() {
        let continuation = releaseContinuation
        releaseContinuation = nil
        continuation?.resume()
    }
}

private actor GatedAvailabilityBoundary: CloudSyncEngineBoundary {
    private var accountChangeHandler: (@concurrent @Sendable () async -> Void)?
    private var firstAvailabilityStarted = false
    private var availabilityStartWaiters: [CheckedContinuation<Void, Never>] = []
    private var availabilityContinuation: CheckedContinuation<Void, any Error>?
    private var startCount = 0
    private var startContinuation: CheckedContinuation<Void, Never>?
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var running = false

    func accountAvailability() async throws -> CloudSyncAccountAvailability {
        if !firstAvailabilityStarted {
            firstAvailabilityStarted = true
            let waiters = availabilityStartWaiters
            availabilityStartWaiters.removeAll()
            waiters.forEach { $0.resume() }
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    availabilityContinuation = continuation
                }
            } onCancel: {
                Task { await self.cancelAvailability() }
            }
        }
        return .privateAccount
    }

    private func cancelAvailability() {
        let continuation = availabilityContinuation
        availabilityContinuation = nil
        continuation?.resume(throwing: CancellationError())
    }

    func setAccountChangeHandler(_ handler: (@concurrent @Sendable () async -> Void)?) async {
        accountChangeHandler = handler
    }

    func emitAccountChange() async {
        running = false
        let handler = accountChangeHandler
        await handler?()
    }

    func start() async throws {
        startCount += 1
        if startCount == 1 {
            let waiters = startWaiters
            startWaiters.removeAll()
            waiters.forEach { $0.resume() }
            await withCheckedContinuation { startContinuation = $0 }
        }
        running = true
    }

    func stop() async { running = false }

    func upload(
        records: [CKRecord],
        deletions: [CKRecord.ID]
    ) async throws -> CloudSyncUploadConfirmation {
        _ = deletions
        return CloudSyncUploadConfirmation(confirming: records)
    }

    func waitUntilFirstAvailabilityStarted() async {
        guard !firstAvailabilityStarted else { return }
        await withCheckedContinuation { availabilityStartWaiters.append($0) }
    }

    func waitUntilGatedStart() async {
        guard startContinuation == nil else { return }
        await withCheckedContinuation { startWaiters.append($0) }
    }

    func releaseGatedStart() {
        let continuation = startContinuation
        startContinuation = nil
        continuation?.resume()
    }
}

private actor GatedStartupBoundary: CloudSyncEngineBoundary {
    private let gateInitialStart: Bool
    private var accountChangeHandler: (@concurrent @Sendable () async -> Void)?
    private var startContinuation: CheckedContinuation<Void, Never>?
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var starts = 0
    private var running = false

    init(gateInitialStart: Bool) {
        self.gateInitialStart = gateInitialStart
    }

    func accountAvailability() async -> CloudSyncAccountAvailability { .privateAccount }

    func setAccountChangeHandler(_ handler: (@concurrent @Sendable () async -> Void)?) async {
        accountChangeHandler = handler
    }

    func start() async throws {
        starts += 1
        if gateInitialStart, starts == 1 {
            let waiters = startWaiters
            startWaiters.removeAll()
            waiters.forEach { $0.resume() }
            await withCheckedContinuation { startContinuation = $0 }
        }
        running = true
    }

    func stop() async { running = false }

    func upload(
        records: [CKRecord],
        deletions: [CKRecord.ID]
    ) async throws -> CloudSyncUploadConfirmation {
        _ = deletions
        return CloudSyncUploadConfirmation(confirming: records, deletions: deletions)
    }

    func emitAccountChange() async {
        running = false
        let handler = accountChangeHandler
        await handler?()
    }

    func waitForGatedStart() async {
        guard startContinuation == nil else { return }
        await withCheckedContinuation { startWaiters.append($0) }
    }

    func releaseStart() {
        let continuation = startContinuation
        startContinuation = nil
        continuation?.resume()
    }

    func startCount() -> Int { starts }
    func isRunning() -> Bool { running }
}

private enum ThrowingCloudSyncRecordBuilderError: Error {
    case forced
}

private struct ThrowingHostRecordBuilder: CloudSyncRecordBuilding {
    func sampleRecord(from sample: PingResult) async -> CKRecord {
        PingSampleRecordMapper.record(from: sample)
    }

    func hostRecord(from host: CloudSyncHostVersion) async throws -> CKRecord {
        _ = host
        throw ThrowingCloudSyncRecordBuilderError.forced
    }
}

private enum ThrowingUploadBoundaryError: Error {
    case forced
}

private actor ThrowingUploadBoundary: CloudSyncEngineBoundary {
    func accountAvailability() async -> CloudSyncAccountAvailability { .privateAccount }
    func start() async throws {}
    func stop() async {}

    func upload(
        records: [CKRecord],
        deletions: [CKRecord.ID]
    ) async throws -> CloudSyncUploadConfirmation {
        _ = records
        _ = deletions
        throw ThrowingUploadBoundaryError.forced
    }
}

private struct GatedRemoteSQLiteHistoryStore: PingHistoryStore, CloudSyncHistoryMetadataStoring {
    let destination: SQLiteHistoryStore
    let beforeWrite: DeferredCancellationGate
    let afterWrite: DeferredCancellationGate
    var afterConfirmation: DeferredCancellationGate? = nil

    func append(_ result: PingResult) async { await destination.append(result) }
    func upsertRemoteSamples(_ results: [PingResult]) async throws {
        await beforeWrite.run()
        try await destination.upsertRemoteSamples(results)
        await afterWrite.run()
    }
    func deleteSamples(ids: [UUID]) async throws { try await destination.deleteSamples(ids: ids) }
    func pendingSampleDeletions() async throws -> Set<UUID> { try await destination.pendingSampleDeletions() }
    func markPendingSampleDeletions(_ ids: [UUID]) async throws { try await destination.markPendingSampleDeletions(ids) }
    func confirmSampleDeletions(_ ids: [UUID]) async throws {
        try await destination.confirmSampleDeletions(ids)
        await afterConfirmation?.run()
    }
    func pendingSampleDeletionBatch(limit: Int) async throws -> [UUID] {
        try await destination.pendingSampleDeletionBatch(limit: limit)
    }
    func pendingSampleDeletionBatch(limit: Int, after id: UUID?) async throws -> [UUID] {
        try await destination.pendingSampleDeletionBatch(limit: limit, after: id)
    }
    func pendingSampleDeletions(matching ids: [UUID]) async throws -> Set<UUID> {
        try await destination.pendingSampleDeletions(matching: ids)
    }
    func deleteSamplesAndMarkPendingDeletions(ids: [UUID]) async throws {
        try await destination.deleteSamplesAndMarkPendingDeletions(ids: ids)
    }
    func rejectedHostVersionReceipt(
        hostID: UUID, wireModifiedAt: Date, receivedAtIfNew: Date?
    ) async throws -> Date? {
        try await destination.rejectedHostVersionReceipt(
            hostID: hostID, wireModifiedAt: wireModifiedAt, receivedAtIfNew: receivedAtIfNew
        )
    }
    func removeRejectedHostVersions(hostID: UUID) async throws {
        try await destination.removeRejectedHostVersions(hostID: hostID)
    }
    func samples(hostID: UUID, since: Date, limit: Int) async -> [PingResult] {
        await destination.samples(hostID: hostID, since: since, limit: limit)
    }
    func latestSamples(hostID: UUID, since: Date, limit: Int) async -> [PingResult] {
        await destination.latestSamples(hostID: hostID, since: since, limit: limit)
    }
    func prune(olderThan cutoff: Date) async { await destination.prune(olderThan: cutoff) }
    func deleteAll() async { await destination.deleteAll() }
}

private actor TombstoneReceiverHistoryStore: PingHistoryStore, PendingSampleDeletionStoring {
    private enum Failure: Error { case forced }
    private var rows: [UUID: PingResult] = [:]
    private var pending: Set<UUID> = []
    private var readFails = false
    private var deleteFails = false
    private var tombstoneDuringUpsert: UUID?
    private var fallbackPrunes = 0
    private var ignoresDeletes = false

    func ignoreDeletes() { ignoresDeletes = true }

    func configure(readFails: Bool = false, deleteFails: Bool = false, tombstoneDuringUpsert: UUID? = nil) {
        self.readFails = readFails
        self.deleteFails = deleteFails
        self.tombstoneDuringUpsert = tombstoneDuringUpsert
    }
    func append(_ result: PingResult) { rows[result.id] = result }
    func append(_ results: [PingResult]) { results.forEach { rows[$0.id] = $0 } }
    func upsertRemoteSamples(_ results: [PingResult]) {
        append(results)
        if let tombstoneDuringUpsert { pending.insert(tombstoneDuringUpsert) }
    }
    func deleteSamples(ids: [UUID]) throws {
        if deleteFails { throw Failure.forced }
        if ignoresDeletes { return }
        ids.forEach { rows[$0] = nil }
    }
    func pendingSampleDeletions() throws -> Set<UUID> {
        if readFails { throw Failure.forced }
        return pending
    }
    func markPendingSampleDeletions(_ ids: [UUID]) { pending.formUnion(ids) }
    func confirmSampleDeletions(_ ids: [UUID]) { pending.subtract(ids) }
    func storedIDs() -> Set<UUID> { Set(rows.keys) }
    func samples(hostID: UUID, since: Date, limit: Int) -> [PingResult] {
        Array(rows.values.filter { $0.hostID == hostID && $0.timestamp >= since }.prefix(limit))
    }
    func latestSamples(hostID: UUID, since: Date, limit: Int) -> [PingResult] {
        samples(hostID: hostID, since: since, limit: limit)
    }
    func sampleIDs(olderThan cutoff: Date, limit: Int) -> [UUID] {
        Array(rows.values.filter { $0.timestamp < cutoff }.map(\.id).prefix(limit))
    }
    func prune(olderThan cutoff: Date) { fallbackPrunes += 1 }
    func pruneCount() -> Int { fallbackPrunes }
    func deleteAll() { rows.removeAll() }
}
