import CloudKit
import Foundation
import SQLite3
import XCTest
import PingScopeCore
@testable import PingScopeCloudSync

final class CloudSyncDrainHardeningTests: XCTestCase {
    func testSampleReceiptDoesNotDependOnReadableHostStorage() async throws {
        let suite = "UnreadableHosts.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let damaged = Data("not an envelope".utf8)
        defaults.set(damaged, forKey: SharedHostStoreKeys.current)
        let store = UserDefaultsSharedHostStore(defaults: defaults, legacyPlatform: .macOS)
        XCTAssertEqual(store.load().source, .unreadable)
        let service = makeService(history: DrainHardeningOutbox(), boundary: DrainHardeningBoundary(), hostStore: store)
        let host = HostConfig(displayName: "Example", address: "example.org")
        let sample = PingResult.success(hostID: host.id, latency: .milliseconds(18)).withHostMetadata(from: host)
        let applied = await service.applyRemoteChanges(records: [PingSampleRecordMapper.record(from: sample)])
        XCTAssertTrue(applied)
        let hostRecord = try MonitoredHostRecordMapper.record(from: host, modifiedAt: Date())
        let hostApplied = await service.applyRemoteChanges(records: [hostRecord])
        XCTAssertFalse(hostApplied)
        XCTAssertEqual(defaults.data(forKey: SharedHostStoreKeys.current), damaged)
    }

    func testInitialHostUploadNormalizesNonfiniteThresholdBeforeCheckingSnapshotStability() async throws {
        let boundary = DrainHardeningBoundary()
        var host = HostConfig(displayName: "Legacy", address: "example.org")
        host.thresholds.degradedMilliseconds = .nan
        let suite = "NonfiniteThreshold.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(try SharedHostStoreCodec.encode(.init(hosts: [host])), forKey: SharedHostStoreKeys.current)
        let store = UserDefaultsSharedHostStore(defaults: defaults, legacyPlatform: .macOS)
        let service = makeService(history: DrainHardeningOutbox(), boundary: boundary, hostStore: store)
        await service.setEnabled(true, hosts: [host])
        let uploaded = await boundary.hostConfigs()
        XCTAssertEqual(uploaded, [try XCTUnwrap(host.sanitizedForStorage())])
        await service.setEnabled(false, hosts: [])
    }

    func testOfflineHostDeletionRetriesWithoutHintOrNewSample() async throws {
        let boundary = DrainHardeningBoundary()
        let sleeper = GatedBackoffRecordingSleeper()
        defer { sleeper.cancelAll() }
        let service = makeService(history: DrainHardeningOutbox(), boundary: boundary, sleep: { try await sleeper.sleep(for: $0) })
        await service.setEnabled(true, hosts: [])
        let id = UUID()
        await boundary.failWholeUploads(count: 2, error: CKError(.networkUnavailable))
        await service.deleteHost(id: id)
        for attempt in 1...2 {
            try await sleeper.waitForBackoffCount(attempt)
            XCTAssertTrue(sleeper.releaseNext())
        }
        try await waitForDrain { await boundary.deletionBatches().count == 3 }
        let batches = await boundary.deletionBatches()
        XCTAssertEqual(batches, [[id], [id], [id]])
        XCTAssertEqual(sleeper.backoffDelays(), [.seconds(5), .seconds(10)])
        await service.setEnabled(false, hosts: [])
    }

    func testHostReplayBacksOffAndHonorsLongerCloudKitDelays() {
        let schedule = (0...8).map {
            PingScopeCloudSyncService.hostReplayDelay(previousFailures: $0, serverDelay: nil)
        }
        XCTAssertEqual(schedule, [5, 10, 20, 40, 80, 160, 300, 300, 300].map { Duration.seconds($0) })
        XCTAssertEqual(
            PingScopeCloudSyncService.hostReplayDelay(previousFailures: 3, serverDelay: .seconds(1)),
            .seconds(40)
        )
        XCTAssertEqual(
            PingScopeCloudSyncService.hostReplayDelay(previousFailures: 8, serverDelay: .seconds(900)),
            .seconds(900)
        )
    }

    func testInterveningSharedStoreReadCannotEraseUnrelatedLocalHostDuringRemoteReceipt() async throws {
        let suite = "ConcurrentHostReceipt.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let receiver = UserDefaultsSharedHostStore(defaults: defaults, legacyPlatform: .macOS)
        let app = UserDefaultsSharedHostStore(defaults: defaults, legacyPlatform: .macOS)
        let original = HostConfig(displayName: "Original", address: "1.1.1.1")
        let local = HostConfig(displayName: "Local", address: "local.example")
        var remote = original
        remote.displayName = "Remote"
        try app.save(.init(hosts: [original]))
        let gate = ManualCloudSleeper()
        defer { gate.cancelAll() }
        let service = makeService(
            history: HostDeletionCleanupHistoryStore(receiptGate: gate),
            boundary: DrainHardeningBoundary(), hostStore: receiver
        )
        await service.setEnabled(true, hosts: [original])
        let record = try MonitoredHostRecordMapper.record(from: remote, modifiedAt: Date().addingTimeInterval(10))
        let apply = Task { await service.applyRemoteChanges(records: [record]) }
        registerCleanup(for: apply, service: service, gate: gate)
        try await gate.waitForSleepStart()
        try app.save(.init(hosts: [original, local], selectedHostID: local.id))
        _ = receiver.load()
        XCTAssertTrue(gate.releaseNext())
        let applied = await apply.value
        XCTAssertTrue(applied)
        let saved = try XCTUnwrap(receiver.load().state)
        XCTAssertEqual(saved.hosts, [remote, local])
        XCTAssertEqual(saved.selectedHostID, local.id)
    }

    func testRemoteReceiptCannotRestoreHostDeletedAndConfirmedDuringApply() async throws {
        let receiptGate = ManualCloudSleeper()
        defer { receiptGate.cancelAll() }
        let history = HostDeletionCleanupHistoryStore(receiptGate: receiptGate)
        let boundary = DrainHardeningBoundary()
        let original = HostConfig(displayName: "Original", address: "1.1.1.1")
        var remote = original
        remote.displayName = "Older in-flight remote record"
        let hostStore = MutableDrainHostStore(hosts: [original])
        let service = makeService(history: history, boundary: boundary, hostStore: hostStore)
        await service.setEnabled(true, hosts: [original])
        let record = try MonitoredHostRecordMapper.record(from: remote, modifiedAt: Date().addingTimeInterval(10))
        let finished = expectation(description: "remote apply resumes after positive deletion acknowledgement")
        let apply = Task {
            let result = await service.applyRemoteChanges(records: [record])
            finished.fulfill()
            return result
        }
        registerCleanup(for: apply, service: service, gate: receiptGate)
        try await receiptGate.waitForSleepStart()
        try hostStore.save(SharedHostStoreState(hosts: []))
        await service.deleteHost(id: original.id)
        let deleted = await boundary.deletionBatches()
        XCTAssertEqual(deleted, [[original.id]])
        XCTAssertTrue(receiptGate.releaseNext())
        try await waitForCloudCompletion([finished])
        let applied = await apply.value
        XCTAssertTrue(applied)
        XCTAssertEqual(hostStore.load().state?.hosts, [], "clearing the acknowledged outbox entry must not admit an older in-flight remote record")
    }

    func testRemoteReceiptKeepsLaterLocalRestorationAcrossDeletionConfirmation() async throws {
        for confirmBeforeRestore in [false, true] {
            let receiptGate = ManualCloudSleeper()
            defer { receiptGate.cancelAll() }
            let history = HostDeletionCleanupHistoryStore(receiptGate: receiptGate)
            let boundary = DrainHardeningBoundary()
            let original = HostConfig(displayName: "Original", address: "1.1.1.1")
            let sibling = HostConfig(displayName: "Sibling", address: "8.8.8.8")
            var remote = original
            remote.displayName = "Remote before local incarnation changed"
            var restored = original
            restored.displayName = "Current local restoration"
            var editedSibling = sibling
            editedSibling.displayName = "Unrelated saved edit"
            let hostStore = MutableDrainHostStore(hosts: [original, sibling])
            let service = makeService(history: history, boundary: boundary, hostStore: hostStore)
            await service.setEnabled(true, hosts: [original, sibling])
            let restoredAt = Date().addingTimeInterval(1)
            let record = try MonitoredHostRecordMapper.record(from: remote, modifiedAt: restoredAt.addingTimeInterval(3_600))
            let finished = expectation(description: "old remote apply preserves current local incarnation")
            let apply = Task {
                let result = await service.applyRemoteChanges(records: [record])
                finished.fulfill()
                return result
            }
            registerCleanup(for: apply, service: service, gate: receiptGate)
            try await receiptGate.waitForSleepStart()
            let deletionOrder = CloudSyncHostSnapshotOrder()
            await service.markHostDeletion(original.id, snapshotOrder: deletionOrder)
            try hostStore.save(SharedHostStoreState(hosts: [sibling]))
            if confirmBeforeRestore {
                await service.deleteHost(id: original.id, snapshotOrder: deletionOrder)
            }
            let restoreOrder = CloudSyncHostSnapshotOrder()
            try hostStore.save(SharedHostStoreState(hosts: [restored, editedSibling]))
            await service.reserveHostEdits([restored], modifiedAt: restoredAt, snapshotOrder: restoreOrder)
            _ = await service.uploadHosts([restored], modifiedAt: restoredAt, snapshotOrder: restoreOrder)
            XCTAssertTrue(receiptGate.releaseNext())
            try await waitForCloudCompletion([finished])
            let applied = await apply.value
            XCTAssertTrue(applied)
            XCTAssertEqual(hostStore.load().state?.hosts, [restored, editedSibling], "rejected remote state must preserve the current local restore and unrelated saved changes")
            await service.deleteHost(id: original.id, snapshotOrder: deletionOrder)
            _ = await service.uploadHosts([restored], modifiedAt: restoredAt, snapshotOrder: restoreOrder)
            let deletions = await boundary.deletionBatches()
            XCTAssertEqual(deletions, [[original.id]], "D is confirmed once, without an old receipt retiring or reviving it")
            let uploads = await boundary.hostRecords().filter { $0.config.id == original.id }
            XCTAssertEqual(uploads.last, MonitoredHostRecord(config: restored, modifiedAt: restoredAt), "the rejected receipt must not supersede R's original reservation")
        }
    }

    func testRemoteHostApplyPreservesDeletionMarkedDuringMetadataRead() async throws {
        let receiptGate = ManualCloudSleeper()
        defer { receiptGate.cancelAll() }
        let history = HostDeletionCleanupHistoryStore(receiptGate: receiptGate)
        let boundary = DrainHardeningBoundary()
        let original = HostConfig(displayName: "Original", address: "1.1.1.1")
        var remote = original
        remote.displayName = "Remote edit"
        let hostStore = MutableDrainHostStore(hosts: [original])
        let service = makeService(history: history, boundary: boundary, hostStore: hostStore)
        await service.setEnabled(true, hosts: [original])
        let record = try MonitoredHostRecordMapper.record(from: remote, modifiedAt: Date().addingTimeInterval(10))
        let finished = expectation(description: "remote apply finishes after local deletion")
        let apply = Task {
            let result = await service.applyRemoteChanges(records: [record])
            finished.fulfill()
            return result
        }
        registerCleanup(for: apply, service: service, gate: receiptGate)
        try await receiptGate.waitForSleepStart()
        let deletionOrder = CloudSyncHostSnapshotOrder()
        await service.markHostDeletion(original.id, snapshotOrder: deletionOrder)
        try hostStore.save(SharedHostStoreState(hosts: []))
        XCTAssertTrue(receiptGate.releaseNext())
        try await waitForCloudCompletion([finished])
        let applied = await apply.value
        XCTAssertTrue(applied)
        XCTAssertEqual(hostStore.load().state?.hosts, [], "a receipt that began before deletion must not restore the deleted host")
        await service.deleteHost(id: original.id, snapshotOrder: deletionOrder)
        let deletions = await boundary.deletionBatches()
        XCTAssertEqual(deletions, [[original.id]], "remote acceptance must not consume the newer local tombstone")
    }

    func testDeletionCapturedDuringRemoteApplyCanMarkAndConfirmAfterAcceptance() async throws {
        let receiptGate = ManualCloudSleeper()
        defer { receiptGate.cancelAll() }
        let history = HostDeletionCleanupHistoryStore(receiptGate: receiptGate)
        let boundary = DrainHardeningBoundary()
        let hostStore = MutableDrainHostStore(hosts: [])
        let service = makeService(history: history, boundary: boundary, hostStore: hostStore)
        await service.setEnabled(true, hosts: [])
        let host = HostConfig(displayName: "Remote host", address: "1.1.1.1")
        let modifiedAt = Date()
        let record = try MonitoredHostRecordMapper.record(from: host, modifiedAt: modifiedAt)
        let finished = expectation(description: "remote apply commits before the delayed mark")
        let apply = Task {
            let result = await service.applyRemoteChanges(records: [record])
            finished.fulfill()
            return result
        }
        registerCleanup(for: apply, service: service, gate: receiptGate)
        try await receiptGate.waitForSleepStart()
        // App work captures D now, but its reservation tail can delay the
        // actor hop until after the remote operation has committed.
        let deletionOrder = CloudSyncHostSnapshotOrder()
        let staleSaveOrder = CloudSyncHostSnapshotOrder()
        XCTAssertTrue(receiptGate.releaseNext())
        try await waitForCloudCompletion([finished])
        let applied = await apply.value
        XCTAssertTrue(applied)
        try hostStore.save(SharedHostStoreState(hosts: []))
        await service.deleteHost(id: host.id, snapshotOrder: deletionOrder)
        let deletions = await boundary.deletionBatches()
        XCTAssertEqual(deletions, [[host.id]], "capture after remote receipt must remain eligible even when mark arrives after acceptance")

        // D may retire the remote configuration, but cannot move its later
        // save-acceptance cutoff backward and revive a pre-acceptance save.
        var staleHost = host
        staleHost.displayName = "Stale queued save"
        _ = await service.uploadHosts([staleHost], modifiedAt: modifiedAt.addingTimeInterval(2), snapshotOrder: staleSaveOrder)
        let staleUploads = await boundary.hostConfigs()
        XCTAssertTrue(staleUploads.isEmpty)

        // A positive deletion must also clear accepted configuration metadata.
        // Otherwise this legitimate same-config recreation is mistaken for an
        // already acknowledged upload and silently omitted.
        let restored = await service.uploadHosts([host], modifiedAt: modifiedAt.addingTimeInterval(1))
        XCTAssertTrue(restored)
        let uploads = await boundary.hostConfigs()
        XCTAssertEqual(uploads, [host])
        await service.deleteHost(id: host.id, snapshotOrder: deletionOrder)
        let afterRetiredCall = await boundary.deletionBatches()
        XCTAssertEqual(afterRetiredCall, deletions, "the acknowledged old D cannot delete its later recreation")
    }

    func testOlderCapturedDeletionRetiresOnlyAfterSuccessfulRemoteHostSave() async throws {
        for failsSave in [true, false] {
            let boundary = DrainHardeningBoundary()
            let hostStore = MutableDrainHostStore(hosts: [], failsSave: failsSave)
            let service = makeService(history: DrainHardeningOutbox(), boundary: boundary, hostStore: hostStore)
            await service.setEnabled(true, hosts: [])
            let host = HostConfig(displayName: "Remote host", address: "1.1.1.1")
            let olderDeletion = CloudSyncHostSnapshotOrder()
            let record = try MonitoredHostRecordMapper.record(from: host, modifiedAt: Date())
            let applied = await service.applyRemoteChanges(records: [record])
            XCTAssertEqual(applied, !failsSave)
            XCTAssertEqual(hostStore.load().state?.hosts, failsSave ? [] : [host])
            await service.deleteHost(id: host.id, snapshotOrder: olderDeletion)
            let deletions = await boundary.deletionBatches()
            XCTAssertEqual(deletions, failsSave ? [[host.id]] : [], "only a committed newer remote operation retires the older captured delete")
        }
    }

    func testFailedRestorationAfterDeleteConfirmationRetriesWithoutAnotherEdit() async throws {
        let boundary = DrainHardeningBoundary()
        let sleeper = GatedBackoffRecordingSleeper()
        defer { sleeper.cancelAll() }
        let host = HostConfig(displayName: "Restored", address: "restored.example")
        let service = makeService(
            history: DrainHardeningOutbox(), boundary: boundary, hosts: [host],
            sleep: { try await sleeper.sleep(for: $0) }
        )
        await service.setEnabled(true, hosts: [host])
        let initial = await boundary.hostRecords().count
        let restoredAt = Date().addingTimeInterval(1)
        await boundary.setNextDeletionUploadHook {
            await service.reserveHostEdits([host], modifiedAt: restoredAt)
            await boundary.failNextHostUpload()
        }
        await service.deleteHost(id: host.id)
        try await sleeper.waitForBackoffCount(1)
        XCTAssertTrue(sleeper.releaseNext())
        try await waitForDrain { await boundary.hostRecords().count == initial + 1 }
        let restored = await boundary.hostRecords().last
        XCTAssertEqual(restored, MonitoredHostRecord(config: host, modifiedAt: restoredAt))
    }

    func testHostDeletionRetryAutomaticallyUploadsCurrentReservedRestoration() async throws {
        let boundary = DrainHardeningBoundary()
        let sleeper = GatedBackoffRecordingSleeper()
        defer { sleeper.cancelAll() }
        let service = makeService(history: DrainHardeningOutbox(), boundary: boundary, sleep: { try await sleeper.sleep(for: $0) })
        await service.setEnabled(true, hosts: [])
        let host = HostConfig(displayName: "Restored host", address: "1.1.1.1")
        let deletionOrder = CloudSyncHostSnapshotOrder()
        await boundary.failWholeUploads(count: 1, error: CKError(.requestRateLimited, userInfo: [CKErrorRetryAfterKey: 120.0]))
        await service.deleteHost(id: host.id, snapshotOrder: deletionOrder)
        try await sleeper.waitForBackoffCount(1)
        let restoreOrder = CloudSyncHostSnapshotOrder()
        let restoredAt = Date()
        await service.reserveHostEdits([host], modifiedAt: restoredAt, snapshotOrder: restoreOrder)
        let queued = await service.uploadHosts([host], modifiedAt: restoredAt, snapshotOrder: restoreOrder)
        XCTAssertTrue(queued)
        let beforeRetry = await boundary.hostRecords()
        XCTAssertTrue(beforeRetry.isEmpty, "R1 must wait for the positive D1 acknowledgement")
        XCTAssertTrue(sleeper.releaseNext())
        do { try await waitForDrain { await boundary.hostRecords().count == 1 } } catch DrainHardeningWaitError.timedOut {}
        let afterRetry = await boundary.hostRecords()
        XCTAssertEqual(afterRetry, [MonitoredHostRecord(config: host, modifiedAt: restoredAt)], "the retry continuation must offer the original reservation without another app edit or upload call")
    }

    func testPartialHostDeletionConfirmationReoffersOnlyItsCurrentRestorations() async throws {
        let boundary = DrainHardeningBoundary()
        let sleeper = GatedBackoffRecordingSleeper()
        let sendGate = ManualCloudSleeper()
        defer { sleeper.cancelAll(); sendGate.cancelAll() }
        let service = makeService(history: DrainHardeningOutbox(), boundary: boundary, sleep: { try await sleeper.sleep(for: $0) })
        await service.setEnabled(true, hosts: [])
        let first = HostConfig(displayName: "First restore", address: "1.1.1.1")
        let second = HostConfig(displayName: "Second restore", address: "8.8.8.8")
        await service.markHostDeletion(first.id)
        await service.markHostDeletion(second.id)
        let failedID = CKRecord.ID(recordName: second.id.uuidString, zoneID: PingScopeCloudKitModel.zoneID)
        await boundary.setDeletionFailures([failedID: CKError(.zoneBusy, userInfo: [CKErrorRetryAfterKey: 120.0])])
        await boundary.setNextDeletionUploadHook { try? await sendGate.sleep(for: .seconds(1)) }
        let finished = expectation(description: "partial deletion drain finishes")
        let drain = Task {
            let result = await service.uploadSamples([])
            finished.fulfill()
            return result
        }
        registerCleanup(for: drain, service: service, gate: sendGate)
        try await sendGate.waitForSleepStart()
        let restoreOrder = CloudSyncHostSnapshotOrder()
        let restoredAt = Date()
        await service.reserveHostEdits([first, second], modifiedAt: restoredAt, snapshotOrder: restoreOrder)
        _ = await service.uploadHosts([first, second], modifiedAt: restoredAt, snapshotOrder: restoreOrder)
        XCTAssertTrue(sendGate.releaseNext())
        try await waitForCloudCompletion([finished])
        _ = await drain.value
        let firstPass = await boundary.hostRecords()
        XCTAssertEqual(firstPass, [MonitoredHostRecord(config: first, modifiedAt: restoredAt)], "a failed deletion cannot release its restore alongside a positively acknowledged sibling")
        try await sleeper.waitForBackoffCount(1)
        await boundary.setDeletionFailures([:])
        XCTAssertTrue(sleeper.releaseNext())
        do { try await waitForDrain { await boundary.hostRecords().count == 2 } } catch DrainHardeningWaitError.timedOut {}
        let afterRetry = await boundary.hostRecords()
        XCTAssertEqual(afterRetry, [
            MonitoredHostRecord(config: first, modifiedAt: restoredAt),
            MonitoredHostRecord(config: second, modifiedAt: restoredAt)
        ])
    }

    func testDirectDeletionCompletionRevalidatesRestorationAfterMetadataCleanup() async throws {
        for supersession in ["none", "newer deletion", "remote edit", "disable", "account change"] {
            let sendGate = ManualCloudSleeper()
            let cleanupGate = ManualCloudSleeper()
            defer { sendGate.cancelAll(); cleanupGate.cancelAll() }
            let history = HostDeletionCleanupHistoryStore(cleanupGate: cleanupGate)
            let boundary = DrainHardeningBoundary()
            let service = makeService(history: history, boundary: boundary)
            await service.setEnabled(true, hosts: [])
            let host = HostConfig(displayName: "Restored host", address: "1.1.1.1")
            await boundary.setNextDeletionUploadHook { try? await sendGate.sleep(for: .seconds(1)) }
            let finished = expectation(description: "direct deletion finishes after \(supersession)")
            let deletion = Task {
                await service.deleteHost(id: host.id)
                finished.fulfill()
                return true
            }
            registerCleanup(for: deletion, service: service, gate: cleanupGate)
            try await sendGate.waitForSleepStart()
            let restoreOrder = CloudSyncHostSnapshotOrder()
            let restoredAt = Date()
            await service.reserveHostEdits([host], modifiedAt: restoredAt, snapshotOrder: restoreOrder)
            _ = await service.uploadHosts([host], modifiedAt: restoredAt, snapshotOrder: restoreOrder)
            XCTAssertTrue(sendGate.releaseNext())
            try await cleanupGate.waitForSleepStart()
            switch supersession {
            case "newer deletion": await service.markHostDeletion(host.id)
            case "remote edit":
                var remote = host
                remote.displayName = "Newer remote"
                let record = try MonitoredHostRecordMapper.record(from: remote, modifiedAt: restoredAt.addingTimeInterval(10))
                let applied = await service.applyRemoteChanges(records: [record])
                XCTAssertTrue(applied)
            case "disable": await service.setEnabled(false, hosts: [])
            case "account change":
                await boundary.setAvailability(.unavailable)
                await boundary.emitAccountChange()
            default: break
            }
            XCTAssertTrue(cleanupGate.releaseNext())
            try await waitForCloudCompletion([finished])
            _ = await deletion.value
            let uploads = await boundary.hostRecords()
            XCTAssertEqual(uploads, supersession == "none" ? [MonitoredHostRecord(config: host, modifiedAt: restoredAt)] : [], "continuation must use current authorization and reservation after \(supersession)")
        }
    }

    func testWholeHostDeletionHintDefersLaterPagesAndConcurrentCallers() async throws {
        let history = DrainHardeningOutbox()
        let boundary = DrainHardeningBoundary()
        let sleeper = GatedBackoffRecordingSleeper()
        let sendGate = ManualCloudSleeper()
        defer { sleeper.cancelAll(); sendGate.cancelAll() }
        let service = makeService(history: history, boundary: boundary, sleep: { try await sleeper.sleep(for: $0) })
        await service.setEnabled(true, hosts: [])
        let ids = (0..<201).map { _ in UUID() }.sorted { $0.uuidString < $1.uuidString }
        for id in ids { await service.markHostDeletion(id) }
        await boundary.failWholeUploads(count: 1, error: CKError(.requestRateLimited, userInfo: [CKErrorRetryAfterKey: 120.0]))
        await boundary.setNextDeletionUploadHook { try? await sendGate.sleep(for: .seconds(1)) }
        let drained = expectation(description: "host drain returns after throttled send")
        let owner = Task {
            let result = await service.uploadSamples([])
            drained.fulfill()
            return result
        }
        registerCleanup(for: owner, service: service, gate: sendGate)
        try await sendGate.waitForSleepStart()
        let extraID = UUID()
        await service.markHostDeletion(extraID)
        let callersFinished = expectation(description: "concurrent host callers return without waiting for retry timer")
        let callers = Task {
            await withTaskGroup(of: Void.self) { group in
                group.addTask { await service.deleteHost(id: ids[0]) }
                group.addTask { await service.deleteHost(id: extraID) }
                group.addTask { _ = await service.uploadSamples([]) }
            }
            callersFinished.fulfill()
            return true
        }
        registerCleanup(for: callers, service: service, gate: sendGate)
        XCTAssertTrue(sendGate.releaseNext())
        try await waitForCloudCompletion([drained, callersFinished])
        _ = await owner.value
        _ = await callers.value
        do { try await sleeper.waitForBackoffCount(1) } catch DrainHardeningWaitError.timedOut {}
        let attemptsBeforeRetry = await boundary.deletionBatches()
        XCTAssertEqual(attemptsBeforeRetry, [Array(ids.prefix(200))], "whole-send hint pauses later host pages and concurrent reoffers")
        XCTAssertEqual(sleeper.backoffDelays(), [.seconds(120)])
        XCTAssertEqual(sleeper.pendingBackoffCount(), 1)
        guard sleeper.pendingBackoffCount() == 1 else { return }

        XCTAssertTrue(sleeper.releaseNext())
        try await waitForDrain { await boundary.deletionBatches().count == 3 }
        let retried = await boundary.deletionBatches().dropFirst().flatMap { $0 }
        XCTAssertEqual(Set(retried), Set(ids + [extraID]))
        XCTAssertEqual(retried.count, ids.count + 1, "fresh pending-order drain confirms every retained host once")
        await service.setEnabled(false, hosts: [])
    }

    func testPartialHostDeletionHintDefersFailedIDsButPreservesOtherPageProgress() async throws {
        let history = DrainHardeningOutbox()
        let boundary = DrainHardeningBoundary()
        let sleeper = GatedBackoffRecordingSleeper()
        defer { sleeper.cancelAll() }
        let service = makeService(history: history, boundary: boundary, sleep: { try await sleeper.sleep(for: $0) })
        await service.setEnabled(true, hosts: [])
        let ids = (0..<201).map { _ in UUID() }.sorted { $0.uuidString < $1.uuidString }
        for id in ids { await service.markHostDeletion(id) }
        let failedIDs = Array(ids.prefix(2))
        let records = failedIDs.map { CKRecord.ID(recordName: $0.uuidString, zoneID: PingScopeCloudKitModel.zoneID) }
        await boundary.setDeletionFailures([
            records[0]: CKError(.requestRateLimited, userInfo: [CKErrorRetryAfterKey: 120.0]),
            records[1]: CKError(.zoneBusy, userInfo: [CKErrorRetryAfterKey: 180.0])
        ])
        _ = await service.uploadSamples([])
        do { try await sleeper.waitForBackoffCount(1) } catch DrainHardeningWaitError.timedOut {}
        let firstPass = await boundary.deletionBatches()
        XCTAssertEqual(firstPass, [Array(ids.prefix(200)), Array(ids.suffix(1))], "per-record hints do not imply a global throttle")
        XCTAssertEqual(sleeper.backoffDelays(), [.seconds(180)])
        await service.deleteHost(id: failedIDs[0])
        _ = await service.uploadSamples([])
        let extraID = UUID()
        await service.deleteHost(id: extraID)
        let beforeRetry = await boundary.deletionBatches()
        XCTAssertEqual(beforeRetry, firstPass + [[extraID]], "failed IDs wait, while an unrelated new deletion still progresses")
        guard sleeper.pendingBackoffCount() == 1 else { return }

        await boundary.setDeletionFailures([:])
        XCTAssertTrue(sleeper.releaseNext())
        try await waitForDrain { await boundary.deletionBatches().count == 4 }
        let final = await boundary.deletionBatches()
        XCTAssertEqual(Set(final[3]), Set(failedIDs), "only unconfirmed host tombstones are retried")
        await service.setEnabled(false, hosts: [])
    }

    func testHostDeletionCooldownSurvivesEnableUpdatesAndAccountRecovery() async throws {
        let history = DrainHardeningOutbox()
        let boundary = DrainHardeningBoundary()
        let sleeper = GatedBackoffRecordingSleeper()
        defer { sleeper.cancelAll() }
        let service = makeService(history: history, boundary: boundary, sleep: { try await sleeper.sleep(for: $0) })
        await service.setEnabled(true, hosts: [])
        let firstID = UUID()
        await boundary.failWholeUploads(count: 1, error: CKError(.zoneBusy, userInfo: [CKErrorRetryAfterKey: 120.0]))
        await service.deleteHost(id: firstID)
        do { try await sleeper.waitForBackoffCount(1) } catch DrainHardeningWaitError.timedOut {}
        XCTAssertEqual(sleeper.backoffDelays(), [.seconds(120)])
        guard sleeper.pendingBackoffCount() == 1 else { return }

        await service.setEnabled(true, hosts: [])
        try await sleeper.waitForBackoffCount(2)
        XCTAssertEqual(sleeper.pendingBackoffCount(), 1, "redundant enable replaces the timer, not the server deadline")
        await service.setEnabled(false, hosts: [])
        XCTAssertEqual(sleeper.pendingBackoffCount(), 0)
        XCTAssertFalse(sleeper.releaseNext(), "disable cancels the old timer")
        let secondID = UUID()
        await service.deleteHost(id: secondID)
        await service.setEnabled(true, hosts: [])
        try await sleeper.waitForBackoffCount(3)
        let beforeRecovery = await boundary.deletionBatches()
        XCTAssertEqual(beforeRecovery, [[firstID]], "reenabling returns promptly without bypassing the remaining cooldown")

        await boundary.setAvailability(.unavailable)
        await boundary.emitAccountChange()
        XCTAssertEqual(sleeper.pendingBackoffCount(), 0)
        await boundary.setAvailability(.privateAccount)
        await boundary.emitAccountChange()
        try await sleeper.waitForBackoffCount(4)
        let beforeRelease = await boundary.deletionBatches()
        XCTAssertEqual(beforeRelease, [[firstID]], "account recovery also preserves the same-session deadline")
        let delays = sleeper.backoffDelays()
        for delay in delays.dropFirst() {
            XCTAssertGreaterThan(delay, .seconds(100))
            XCTAssertLessThanOrEqual(delay, .seconds(120))
        }
        XCTAssertEqual(sleeper.pendingBackoffCount(), 1)
        XCTAssertTrue(sleeper.releaseNext())
        try await waitForDrain { await boundary.deletionBatches().count == 2 }
        let final = await boundary.deletionBatches()
        XCTAssertEqual(Set(final[1]), [firstID, secondID])
        await service.setEnabled(false, hosts: [])
    }

    func testHostDeletionRetryReadsNewerDeletionOrderBeforeRestoration() async throws {
        let history = DrainHardeningOutbox()
        let boundary = DrainHardeningBoundary()
        let sleeper = GatedBackoffRecordingSleeper()
        defer { sleeper.cancelAll() }
        let service = makeService(history: history, boundary: boundary, sleep: { try await sleeper.sleep(for: $0) })
        await service.setEnabled(true, hosts: [])
        let host = HostConfig(displayName: "Restored host", address: "1.1.1.1")
        let firstOrder = CloudSyncHostSnapshotOrder()
        await boundary.failWholeUploads(count: 1, error: CKError(.requestRateLimited, userInfo: [CKErrorRetryAfterKey: 120.0]))
        await service.deleteHost(id: host.id, snapshotOrder: firstOrder)
        do { try await sleeper.waitForBackoffCount(1) } catch DrainHardeningWaitError.timedOut {}
        XCTAssertEqual(sleeper.backoffDelays(), [.seconds(120)])
        guard sleeper.pendingBackoffCount() == 1 else { return }

        // D2 supersedes the failed D1 while its server delay is pending.
        // R2 then waits behind D2, so a timer replaying captured D1 cannot
        // confirm D2 or unblock this legitimate later restoration.
        let secondOrder = CloudSyncHostSnapshotOrder()
        await service.markHostDeletion(host.id, snapshotOrder: secondOrder)
        let restoreOrder = CloudSyncHostSnapshotOrder()
        let restoredAt = Date()
        await service.reserveHostEdits([host], modifiedAt: restoredAt, snapshotOrder: restoreOrder)
        XCTAssertTrue(sleeper.releaseNext())
        try await waitForDrain {
            _ = await service.uploadHosts([host], modifiedAt: restoredAt, snapshotOrder: restoreOrder)
            return await boundary.hostConfigs() == [host]
        }
        let afterRetry = await boundary.deletionBatches()
        XCTAssertEqual(afterRetry, [[host.id], [host.id]])
        await service.deleteHost(id: host.id, snapshotOrder: firstOrder)
        await service.deleteHost(id: host.id, snapshotOrder: secondOrder)
        let afterRetiredCalls = await boundary.deletionBatches()
        XCTAssertEqual(afterRetiredCalls, afterRetry, "retired D1 and D2 cannot delete the acknowledged R2")
        await service.deleteHost(id: host.id, snapshotOrder: CloudSyncHostSnapshotOrder())
        let afterFreshDelete = await boundary.deletionBatches()
        XCTAssertEqual(afterFreshDelete, afterRetry + [[host.id]])
        await service.setEnabled(false, hosts: [])
    }

    func testHostDeletionWithoutValidHintKeepsExistingImmediateDrainBehavior() async throws {
        for error in [CKError(.unknownItem), CKError(.requestRateLimited, userInfo: [CKErrorRetryAfterKey: Double.nan])] {
            let history = DrainHardeningOutbox()
            let boundary = DrainHardeningBoundary()
            let sleeper = GatedBackoffRecordingSleeper()
            defer { sleeper.cancelAll() }
            let service = makeService(history: history, boundary: boundary, sleep: { try await sleeper.sleep(for: $0) })
            await service.setEnabled(true, hosts: [])
            let ids = (0..<201).map { _ in UUID() }.sorted { $0.uuidString < $1.uuidString }
            for id in ids { await service.markHostDeletion(id) }
            await boundary.failWholeUploads(count: 1, error: error)
            _ = await service.uploadSamples([])
            let initial = await boundary.deletionBatches()
            XCTAssertEqual(initial, [Array(ids.prefix(200)), Array(ids.suffix(1))])
            try await sleeper.waitForBackoffCount(1)
            XCTAssertEqual(sleeper.backoffDelays(), [.seconds(5)])
            _ = await service.flushPendingChanges()
            let retried = await boundary.deletionBatches()
            XCTAssertEqual(retried.count, 3)
            XCTAssertEqual(retried.last, Array(ids.prefix(200)))
            await service.setEnabled(false, hosts: [])
        }
    }

    func testWholeSendDeferredSampleRetriesHonorServerDelayAndFallback() async throws {
        try await assertDeferredSampleRetryDelays(perRecord: false)
    }

    func testPerRecordDeferredSampleRetriesHonorServerDelayAndFallback() async throws {
        try await assertDeferredSampleRetryDelays(perRecord: true)
    }

    private func assertDeferredSampleRetryDelays(perRecord: Bool) async throws {
        let scenarios: [(CKError, Duration)] = [
            (CKError(.quotaExceeded, userInfo: [CKErrorRetryAfterKey: 120.0]), .seconds(120)),
            (CKError(.internalError, userInfo: [CKErrorRetryAfterKey: 180.0]), .seconds(180)),
            (CKError(.quotaExceeded), .seconds(1)),
            (CKError(.internalError, userInfo: [CKErrorRetryAfterKey: Double.nan]), .seconds(1))
        ]
        for (error, expectedDelay) in scenarios {
            let history = DrainHardeningOutbox()
            let boundary = DrainHardeningBoundary()
            let sleeper = GatedBackoffRecordingSleeper()
            defer { sleeper.cancelAll() }
            let service = makeService(history: history, boundary: boundary, sleep: { try await sleeper.sleep(for: $0) })
            await service.setEnabled(true, hosts: [])
            let sample = PingResult.success(hostID: UUID(), latency: .milliseconds(2))
            if perRecord {
                await boundary.setFailures([sample.id: [error]])
            } else {
                await boundary.failWholeUploads(count: 1, error: error)
            }
            try await history.appendAndWait([sample])
            _ = await service.uploadSamples([sample])
            try await sleeper.waitForBackoffCount(1)
            XCTAssertEqual(sleeper.backoffDelays(), [expectedDelay])
            let pending = await history.unsyncedIDs()
            XCTAssertEqual(pending, [sample.id], "deferred errors retain the unconfirmed row")

            let shortHint = CKError(error.code, userInfo: [CKErrorRetryAfterKey: 0.25])
            if perRecord {
                await boundary.setFailures([sample.id: [shortHint]])
            } else {
                await boundary.failWholeUploads(count: 1, error: shortHint)
            }
            XCTAssertTrue(sleeper.releaseNext())
            try await sleeper.waitForBackoffCount(2)
            XCTAssertEqual(sleeper.backoffDelays(), [expectedDelay, .seconds(2)],
                           "a short deferred hint still respects the next local backoff floor")
            XCTAssertTrue(sleeper.releaseNext())
            try await waitForDrain { await history.unsyncedIDs().isEmpty }
            await service.setEnabled(false, hosts: [])
        }
    }

    func testMixedDeferredAndTransientSampleErrorsHonorLongestHintAndAcknowledgeHealthyPeer() async throws {
        for transientSeconds in [90.0, 240.0] {
            let history = DrainHardeningOutbox()
            let boundary = DrainHardeningBoundary()
            let sleeper = GatedBackoffRecordingSleeper()
            defer { sleeper.cancelAll() }
            let service = makeService(history: history, boundary: boundary, sleep: { try await sleeper.sleep(for: $0) })
            await service.setEnabled(true, hosts: [])
            let samples = (0..<4).map { _ in PingResult.success(hostID: UUID(), latency: .milliseconds(2)) }
            await boundary.setFailures([
                samples[0].id: [CKError(.quotaExceeded, userInfo: [CKErrorRetryAfterKey: 120.0])],
                samples[1].id: [CKError(.internalError, userInfo: [CKErrorRetryAfterKey: 180.0])],
                samples[2].id: [CKError(.requestRateLimited, userInfo: [CKErrorRetryAfterKey: transientSeconds])]
            ])
            try await history.appendAndWait(samples)
            _ = await service.uploadSamples(samples)
            try await sleeper.waitForBackoffCount(1)

            XCTAssertEqual(sleeper.backoffDelays(), [.seconds(max(180.0, transientSeconds))])
            let pending = await history.unsyncedIDs()
            let acknowledged = await history.acknowledgedIDs()
            XCTAssertEqual(Set(pending), Set(samples.prefix(3).map(\.id)))
            XCTAssertEqual(acknowledged, [samples[3].id])
            XCTAssertTrue(sleeper.releaseNext())
            try await waitForDrain { await history.unsyncedIDs().isEmpty }
            await service.setEnabled(false, hosts: [])
        }
    }

    func testCapturedLaterDeletionPageCannotDeleteAnAlreadyRestoredHost() async throws {
        let cleanupGate = ManualCloudSleeper()
        defer { cleanupGate.cancelAll() }
        let history = HostDeletionCleanupHistoryStore(cleanupGate: cleanupGate)
        let boundary = DrainHardeningBoundary()
        let service = makeService(history: history, boundary: boundary)
        await service.setEnabled(true, hosts: [])
        let ids = (0..<201).map { _ in UUID() }.sorted { $0.uuidString < $1.uuidString }
        let targetID = try XCTUnwrap(ids.last)
        let deletionOrder = CloudSyncHostSnapshotOrder()
        for id in ids {
            await service.markHostDeletion(id, snapshotOrder: deletionOrder)
        }
        let finished = XCTestExpectation(description: "captured host deletion pages finish")
        let drain = Task {
            let result = await service.uploadSamples([])
            finished.fulfill()
            return result
        }
        registerCleanup(for: drain, service: service, gate: cleanupGate)
        try await cleanupGate.waitForSleepStart()
        let firstPage = await boundary.deletionBatches()
        XCTAssertEqual(firstPage, [Array(ids.prefix(200))])

        // The first page has left the wire queue; only its local metadata
        // cleanup is suspended. Retire page two's D1 and publish its R1 now.
        await service.deleteHost(id: targetID, snapshotOrder: deletionOrder)
        let restored = HostConfig(id: targetID, displayName: "Restored target", address: "1.1.1.1")
        let restoreOrder = CloudSyncHostSnapshotOrder()
        let modifiedAt = Date()
        await service.reserveHostEdits([restored], modifiedAt: modifiedAt, snapshotOrder: restoreOrder)
        let restoredUploaded = await service.uploadHosts([restored], modifiedAt: modifiedAt, snapshotOrder: restoreOrder)
        XCTAssertTrue(restoredUploaded)
        let sentHosts = await boundary.hostConfigs()
        XCTAssertEqual(sentHosts, [restored])

        XCTAssertTrue(cleanupGate.releaseNext())
        try await waitForCloudCompletion([finished])
        let drained = await drain.value
        XCTAssertTrue(drained)
        let sentDeletions = await boundary.deletionBatches().flatMap { $0 }
        XCTAssertEqual(sentDeletions.filter { $0 == targetID }.count, 1,
                       "a captured later page must not delete R1 after D1 has already been acknowledged")
        await service.setEnabled(false, hosts: [])
    }

    func testRetiredExplicitDeletionCannotRemarkAndDeleteRestoredHost() async throws {
        let history = DrainHardeningOutbox()
        let boundary = DrainHardeningBoundary()
        let service = makeService(history: history, boundary: boundary)
        await service.setEnabled(true, hosts: [])
        let host = HostConfig(displayName: "Restored target", address: "1.1.1.1")
        let firstDeletionOrder = CloudSyncHostSnapshotOrder()
        await service.markHostDeletion(host.id, snapshotOrder: firstDeletionOrder)
        await service.deleteHost(id: host.id, snapshotOrder: firstDeletionOrder)
        let restoreOrder = CloudSyncHostSnapshotOrder()
        let modifiedAt = Date()
        await service.reserveHostEdits([host], modifiedAt: modifiedAt, snapshotOrder: restoreOrder)
        let uploaded = await service.uploadHosts([host], modifiedAt: modifiedAt, snapshotOrder: restoreOrder)
        XCTAssertTrue(uploaded)

        await service.deleteHost(id: host.id, snapshotOrder: firstDeletionOrder)

        let afterOldCall = await boundary.deletionBatches()
        XCTAssertEqual(afterOldCall, [[host.id]], "an old explicit D1 cannot recreate a retired tombstone and send again")
        let nextDeletionOrder = CloudSyncHostSnapshotOrder()
        await service.markHostDeletion(host.id, snapshotOrder: nextDeletionOrder)
        await service.deleteHost(id: host.id, snapshotOrder: nextDeletionOrder)
        let afterNewDeletion = await boundary.deletionBatches()
        XCTAssertEqual(afterNewDeletion, [[host.id], [host.id]], "a genuinely later D2 still deletes the restored host")
        await service.setEnabled(false, hosts: [])
    }

    func testPermanentSampleDeletionFailuresWaitForAnotherSyncSignal() async throws {
        for wholeBatch in [false, true] {
            let history = DrainHardeningOutbox()
            let boundary = DrainHardeningBoundary()
            let sleeper = GatedBackoffRecordingSleeper()
            defer { sleeper.cancelAll() }
            let service = makeService(history: history, boundary: boundary, sleep: { try await sleeper.sleep(for: $0) })
            await service.setEnabled(true, hosts: [])
            await service.drainPendingSampleDeletions()
            let id = UUID()
            let recordID = CKRecord.ID(recordName: id.uuidString, zoneID: PingScopeCloudKitModel.zoneID)
            if wholeBatch {
                await boundary.failWholeUploads(count: 1, error: CKError(.permissionFailure))
            } else {
                await boundary.setDeletionFailures([recordID: CKError(.invalidArguments)])
            }
            try await service.markSampleDeletions([id])
            await service.drainPendingSampleDeletions()
            try await Task.sleep(for: .milliseconds(50))
            let pending = try await history.pendingSampleDeletions()
            XCTAssertEqual(pending, [id])
            XCTAssertTrue(sleeper.backoffDelays().isEmpty)
            sleeper.cancelAll()
            await boundary.setDeletionFailures([:])
            await service.drainPendingSampleDeletions()
            let cleared = try await history.pendingSampleDeletions()
            XCTAssertTrue(cleared.isEmpty)
            await service.setEnabled(false, hosts: [])
        }
    }

    func testPartialDeletionFailuresRetainLongestServerDelayAndOnlyFailedTombstones() async throws {
        let history = DrainHardeningOutbox()
        let boundary = DrainHardeningBoundary()
        let sleeper = GatedBackoffRecordingSleeper()
        defer { sleeper.cancelAll() }
        let service = makeService(history: history, boundary: boundary, sleep: { try await sleeper.sleep(for: $0) })
        await service.setEnabled(true, hosts: [])
        await service.drainPendingSampleDeletions()
        let ids = (0..<3).map { _ in UUID() }
        let recordIDs = ids.map { CKRecord.ID(recordName: $0.uuidString, zoneID: PingScopeCloudKitModel.zoneID) }
        await boundary.setDeletionFailures([
            recordIDs[1]: CKError(.requestRateLimited, userInfo: [CKErrorRetryAfterKey: 120.0]),
            recordIDs[2]: CKError(.serviceUnavailable, userInfo: [CKErrorRetryAfterKey: 180.0])
        ])
        try await service.markSampleDeletions(ids)
        await service.drainPendingSampleDeletions()
        try await sleeper.waitForBackoffCount(1)

        XCTAssertEqual(sleeper.backoffDelays(), [.seconds(180)])
        let pending = try await history.pendingSampleDeletions()
        XCTAssertEqual(pending, Set(ids.suffix(2)), "only individually confirmed IDs leave the durable outbox")
        await boundary.setDeletionFailures([:])
        XCTAssertTrue(sleeper.releaseNext())
        try await waitForDrain { (try? await history.pendingSampleDeletions().isEmpty) == true }
        let batches = await boundary.deletionBatches()
        XCTAssertEqual(batches.count, 2)
        XCTAssertEqual(Set(batches[1]), Set(ids.suffix(2)))
        await service.setEnabled(false, hosts: [])
    }

    func testNewDeletionReturnsWhileAnEarlierRetryIsSleeping() async throws {
        let history = DrainHardeningOutbox()
        let boundary = DrainHardeningBoundary()
        let sleeper = GatedBackoffRecordingSleeper()
        defer { sleeper.cancelAll() }
        let service = makeService(history: history, boundary: boundary, sleep: { try await sleeper.sleep(for: $0) })
        await service.setEnabled(true, hosts: [])
        await service.drainPendingSampleDeletions()
        let first = UUID(), second = UUID()
        await boundary.failWholeUploads(count: 1, error: CKError(.requestRateLimited, userInfo: [CKErrorRetryAfterKey: 120.0]))
        try await service.deleteSamples(ids: [first])
        try await sleeper.waitForBackoffCount(1)
        let result = await TimeoutRace.run(.seconds(1), joinTimeout: .zero) {
            try await service.deleteSamples(ids: [second])
        }
        guard case .success = result else {
            await service.setEnabled(false, hosts: [])
            return XCTFail("A durable deletion should not wait for the retry timer")
        }
        let pending = try await history.pendingSampleDeletions()
        XCTAssertEqual(pending, [first, second])
        let attempts = await boundary.deletionBatches()
        XCTAssertEqual(attempts, [[first]])
        XCTAssertTrue(sleeper.releaseNext())
        try await waitForDrain { (try? await history.pendingSampleDeletions().isEmpty) == true }
        await service.setEnabled(false, hosts: [])
    }

    func testDeletionRetryHonorsServerDelayBeyondLocalCapAndNestedErrors() async throws {
        let itemID = CKRecord.ID(recordName: UUID().uuidString, zoneID: PingScopeCloudKitModel.zoneID)
        let scenarios: [(CKError, Duration)] = [
            (CKError(.requestRateLimited, userInfo: [CKErrorRetryAfterKey: 120.0]), .seconds(120)),
            (CKError(.partialFailure, userInfo: [
                CKErrorRetryAfterKey: 2.0,
                CKPartialErrorsByItemIDKey: [itemID: CKError(.serviceUnavailable, userInfo: [CKErrorRetryAfterKey: 180.0])]
            ]), .seconds(180)),
            (CKError(.requestRateLimited, userInfo: [CKErrorRetryAfterKey: -1.0]), .seconds(1)),
            (CKError(.serviceUnavailable, userInfo: [CKErrorRetryAfterKey: Double.infinity]), .seconds(1)),
            (CKError(.requestRateLimited, userInfo: [CKErrorRetryAfterKey: Double.nan]), .seconds(1)),
            (CKError(.requestRateLimited, userInfo: [CKErrorRetryAfterKey: Double.greatestFiniteMagnitude]), .seconds(1)),
            (CKError(.requestRateLimited, userInfo: [CKErrorRetryAfterKey: Double(Int64.max)]), .seconds(1))
        ]
        for (error, expectedDelay) in scenarios {
            let history = DrainHardeningOutbox()
            let boundary = DrainHardeningBoundary()
            let sleeper = GatedBackoffRecordingSleeper()
            defer { sleeper.cancelAll() }
            let service = makeService(history: history, boundary: boundary, sleep: { try await sleeper.sleep(for: $0) })
            await service.setEnabled(true, hosts: [])
            await service.drainPendingSampleDeletions()
            let id = UUID()
            try await service.markSampleDeletions([id])
            await boundary.failWholeUploads(count: 1, error: error)
            await service.drainPendingSampleDeletions()
            try await sleeper.waitForBackoffCount(1)
            XCTAssertEqual(sleeper.backoffDelays(), [expectedDelay])
            let pending = try await history.pendingSampleDeletions()
            XCTAssertEqual(pending, [id], "a delayed retry must retain its tombstone")

            await boundary.failWholeUploads(count: 1, error: CKError(.requestRateLimited, userInfo: [CKErrorRetryAfterKey: 0.25]))
            XCTAssertTrue(sleeper.releaseNext())
            try await sleeper.waitForBackoffCount(2)
            XCTAssertEqual(sleeper.backoffDelays(), [expectedDelay, .seconds(2)], "a short server delay cannot bypass the local exponential floor")
            await service.setEnabled(false, hosts: [])
            XCTAssertEqual(sleeper.pendingBackoffCount(), 0)
        }
    }

    func testSampleRetryHonorsServerDelayBeyondLocalCap() async throws {
        let history = DrainHardeningOutbox()
        let boundary = DrainHardeningBoundary()
        let sleeper = GatedBackoffRecordingSleeper()
        defer { sleeper.cancelAll() }
        let service = makeService(history: history, boundary: boundary, sleep: { try await sleeper.sleep(for: $0) })
        let sample = PingResult.success(hostID: UUID(), latency: .milliseconds(2))
        await boundary.setFailures([sample.id: [CKError(.requestRateLimited, userInfo: [CKErrorRetryAfterKey: 120.0])]])
        await service.setEnabled(true, hosts: [])
        try await history.appendAndWait([sample])
        _ = await service.uploadSamples([sample])
        try await sleeper.waitForBackoffCount(1)
        XCTAssertEqual(sleeper.backoffDelays(), [.seconds(120)])
        let pending = await history.unsyncedIDs()
        XCTAssertEqual(pending, [sample.id])
        await service.setEnabled(false, hosts: [])
    }

    func testStableIDRestoreQueuedBeforeDeletionConfirmationUploads() async throws {
        for hasPriorReservation in [false, true] {
            let restored = HostConfig.defaultInternet
            let history = DrainHardeningOutbox()
            let boundary = DrainHardeningBoundary()
            let service = makeService(history: history, boundary: boundary, hosts: [restored])
            await service.setEnabled(true, hosts: [restored])
            if hasPriorReservation {
                var edited = restored
                edited.displayName = "Explicitly edited before deletion"
                let editedAt = Date()
                let editedOrder = CloudSyncHostSnapshotOrder()
                await service.reserveHostEdits([edited], modifiedAt: editedAt, snapshotOrder: editedOrder)
                _ = await service.uploadHosts([edited], modifiedAt: editedAt, snapshotOrder: editedOrder)
            }
            let previousHosts = await boundary.hostConfigs()
            let gate = ManualCloudSleeper()
            defer { gate.cancelAll() }
            await boundary.setNextSampleUploadHook { try? await gate.sleep(for: .seconds(1)) }
            try await history.appendAndWait([.success(hostID: restored.id, latency: .milliseconds(1))])
            await service.samplesDidBecomeDurable()
            try await gate.waitForSleepStart()
            await service.markHostDeletion(restored.id)
            let deleted = XCTestExpectation(description: "queued host deletion completes")
            let deletion = Task {
                await service.deleteHost(id: restored.id)
                deleted.fulfill()
                return true
            }
            registerCleanup(for: deletion, service: service, gate: gate)
            let restoredAt = Date()
            let restoreOrder = CloudSyncHostSnapshotOrder()
            await service.reserveHostEdits([restored], modifiedAt: restoredAt, snapshotOrder: restoreOrder)
            let uploaded = XCTestExpectation(description: "later stable-ID restore completes")
            let restoration = Task {
                _ = await deletion.value
                let result = await service.uploadHosts([restored], modifiedAt: restoredAt, snapshotOrder: restoreOrder)
                uploaded.fulfill()
                return result
            }
            registerCleanup(for: restoration, service: service, gate: gate)
            XCTAssertTrue(gate.releaseNext())
            try await waitForCloudCompletion([deleted, uploaded])
            let result = await restoration.value
            XCTAssertTrue(result)
            let uploadedHosts = await boundary.hostConfigs()
            XCTAssertEqual(Array(uploadedHosts.dropFirst(previousHosts.count)), [restored], "a restore captured after deletion must upload even though confirmation happened later")
            let deletions = await boundary.deletionBatches()
            XCTAssertEqual(deletions, [[restored.id]])
            await service.setEnabled(false, hosts: [])
        }
    }

    func testMissingCloudWorkObservationsTimeOut() async throws {
        let gate = ManualCloudSleeper()
        defer { gate.cancelAll() }
        let backoff = GatedBackoffRecordingSleeper()
        defer { backoff.cancelAll() }
        let recorded = RecordingCloudSleeper()
        let boundary = DrainHardeningBoundary()
        let firstUpload = SuspendedRetryBoundary()
        let history = DrainHardeningOutbox()
        try await history.appendAndWait([.success(hostID: UUID(), latency: .milliseconds(1))])
        let timeout = Duration.milliseconds(20)
        let observations: [(String, @Sendable () async throws -> Void)] = [
            ("gate entry", { try await gate.waitForSleepStart(timeout: timeout) }),
            ("backoff", { try await backoff.waitForBackoffCount(1, timeout: timeout) }),
            ("retry delay", { try await recorded.waitForDelayCount(1, timeout: timeout) }),
            ("sample send", { try await boundary.waitForSampleBatchCount(1, timeout: timeout) }),
            ("first upload", { try await firstUpload.waitForFirstUpload(timeout: timeout) }),
            ("acknowledgement", { try await history.waitForUnsyncedQueueToEmpty(timeout: timeout) }),
        ]
        for (name, observe) in observations {
            let finished = expectation(description: "Missing \(name) times out")
            let observation = Task {
                defer { finished.fulfill() }
                do {
                    try await observe()
                    XCTFail("Missing \(name) unexpectedly appeared")
                } catch DrainHardeningWaitError.timedOut {
                    // An absent producer must fail observation, not hang it.
                } catch {
                    XCTFail("Unexpected observation error: \(error)")
                }
            }
            await fulfillment(of: [finished], timeout: 1)
            observation.cancel()
        }
    }

    func testTimedOutObservationReleasesEnteredGateAndStopsOwnedWork() async throws {
        let history = DrainHardeningOutbox()
        let boundary = DrainHardeningBoundary()
        let gate = ManualCloudSleeper()
        defer { gate.cancelAll() }
        let service = makeService(history: history, boundary: boundary)
        await service.setEnabled(true, hosts: [])
        try await history.appendAndWait([.success(hostID: UUID(), latency: .milliseconds(1))])
        await boundary.setNextSampleUploadHook { try? await gate.sleep(for: .seconds(1)) }
        let upload = Task { await service.uploadSamples([]) }
        defer { upload.cancel() }
        try await gate.waitForSleepStart()

        let observationFinished = expectation(description: "Suspended upload observation times out")
        let observation = Task {
            defer { observationFinished.fulfill() }
            do {
                try await boundary.waitForSampleBatchCount(2, timeout: .milliseconds(20))
                XCTFail("The suspended upload cannot schedule a second batch")
            } catch DrainHardeningWaitError.timedOut {
                // Expected: the first upload still owns the send gate.
            } catch {
                XCTFail("Unexpected observation error: \(error)")
            }
        }
        defer { observation.cancel() }
        try await waitForCloudCompletion([observationFinished])

        // Closing the gate also rejects a late entrant. Cancellation alone
        // does not reach the coordinator's independently owned upload task.
        gate.cancelAll()
        upload.cancel()
        let stopped = expectation(description: "Owned work stops after observation timeout")
        let lateEntryFinished = expectation(description: "Closed gate rejects late work")
        let lateEntry = Task {
            defer { lateEntryFinished.fulfill() }
            do {
                try await gate.sleep(for: .seconds(1))
                XCTFail("A closed gate must reject late work")
            } catch is CancellationError {
                // A task scheduled after cleanup must not park indefinitely.
            } catch {
                XCTFail("Unexpected closed-gate error: \(error)")
            }
        }
        defer { lateEntry.cancel() }
        let cleanup = Task {
            await service.setEnabled(false, hosts: [])
            _ = await upload.value
            stopped.fulfill()
        }
        await fulfillment(of: [stopped, lateEntryFinished], timeout: 1)
        cleanup.cancel()
        XCTAssertTrue(gate.pendingDelays().isEmpty)
    }

    func testBatchUnknownItemKeepsEveryUnconfirmedDeletionForRetry() async throws {
        let history = DrainHardeningOutbox()
        let boundary = DrainHardeningBoundary()
        let sleeper = GatedBackoffRecordingSleeper()
        defer { sleeper.cancelAll() }
        let service = makeService(history: history, boundary: boundary, sleep: { try await sleeper.sleep(for: $0) })
        await service.setEnabled(true, hosts: [])
        await service.drainPendingSampleDeletions()
        let ids = [UUID(), UUID()]
        try await service.markSampleDeletions(ids)
        await boundary.failWholeUploads(count: 1, error: CKError(.unknownItem))
        await service.drainPendingSampleDeletions()

        let pending = try await history.pendingSampleDeletions()
        XCTAssertEqual(pending, Set(ids), "a batch error does not identify which individual record is absent")
        try await waitForDrain { sleeper.pendingBackoffCount() == 1 }
        XCTAssertTrue(sleeper.releaseNext())
        try await waitForDrain { (try? await history.pendingSampleDeletions().isEmpty) == true }
        let batches = await boundary.deletionBatches()
        XCTAssertEqual(batches.map(Set.init), [Set(ids), Set(ids)])
        await service.setEnabled(false, hosts: [])
    }

    func testDeferredPagesContinueAutomaticallyWithoutRetryingParkedPrefix() async throws {
        let history = DrainHardeningOutbox()
        let boundary = DrainHardeningBoundary()
        let sleeper = GatedBackoffRecordingSleeper()
        defer { sleeper.cancelAll() }
        let service = makeService(history: history, boundary: boundary, sleep: { try await sleeper.sleep(for: $0) })
        let deferred = (0..<600).map { _ in PingResult.success(hostID: UUID(), latency: .milliseconds(1)) }
        let healthy = PingResult.success(hostID: UUID(), latency: .milliseconds(2))
        try await history.appendAndWait(deferred + [healthy])
        await boundary.setFailures(Dictionary(uniqueKeysWithValues: deferred.map {
            ($0.id, Array(repeating: CKError(.permissionFailure), count: 4))
        }))

        await service.setEnabled(true, hosts: [])
        for count in 1...2 {
            try await waitForDrain { sleeper.backoffDelays().count == count }
            let batches = await boundary.sampleBatches()
            XCTAssertEqual(batches.map(\.count), Array(repeating: 300, count: count))
            XCTAssertTrue(sleeper.releaseNext())
        }
        try await waitForDrain { await history.acknowledgedIDs().contains(healthy.id) }
        try await waitForDrain { await service.isSampleDrainIdle }

        let batches = await boundary.sampleBatches()
        let pending = await history.unsyncedIDs()
        XCTAssertEqual(batches.map(\.count), [300, 300, 1])
        XCTAssertEqual(Set(pending), Set(deferred.map(\.id)))
        XCTAssertEqual(sleeper.backoffDelays(), [.seconds(1), .seconds(1)])
        XCTAssertEqual(sleeper.pendingBackoffCount(), 0, "a completed scan must park its failed prefix")
        await service.setEnabled(false, hosts: [])
    }

    func testAutomaticDeferredContinuationStopsAtEndOfEntirelyFailedBacklog() async throws {
        let history = DrainHardeningOutbox()
        let boundary = DrainHardeningBoundary()
        let sleeper = GatedBackoffRecordingSleeper()
        defer { sleeper.cancelAll() }
        let service = makeService(history: history, boundary: boundary, sleep: { try await sleeper.sleep(for: $0) })
        let deferred = (0..<600).map { _ in PingResult.success(hostID: UUID(), latency: .milliseconds(1)) }
        try await history.appendAndWait(deferred)
        await boundary.setFailures(Dictionary(uniqueKeysWithValues: deferred.map {
            ($0.id, Array(repeating: CKError(.permissionFailure), count: 4))
        }))

        await service.setEnabled(true, hosts: [])
        for count in 1...2 {
            try await waitForDrain { sleeper.backoffDelays().count == count }
            XCTAssertTrue(sleeper.releaseNext())
        }
        try await waitForDrain { await service.isSampleDrainIdle }

        let batches = await boundary.sampleBatches()
        let pending = await history.unsyncedIDs()
        XCTAssertEqual(batches.map(\.count), [300, 300])
        XCTAssertEqual(pending.count, 600)
        XCTAssertEqual(sleeper.backoffDelays(), [.seconds(1), .seconds(1)])
        XCTAssertEqual(sleeper.pendingBackoffCount(), 0)
        await service.setEnabled(false, hosts: [])
    }

    func testFreshSampleDuringDeferredContinuationIsNotStranded() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = SQLiteHistoryStore(url: directory.appendingPathComponent("History.sqlite"))
        let boundary = DrainHardeningBoundary()
        let sleeper = GatedBackoffRecordingSleeper()
        defer { sleeper.cancelAll() }
        let service = makeService(history: history, boundary: boundary, sleep: { try await sleeper.sleep(for: $0) })
        let base = Date()
        let deferred = (0..<300).map {
            PingResult.success(hostID: UUID(), latency: .milliseconds(1), timestamp: base.addingTimeInterval(-Double($0)))
        }
        try await history.appendAndWait(deferred)
        await boundary.setFailures(Dictionary(uniqueKeysWithValues: deferred.map {
            ($0.id, Array(repeating: CKError(.permissionFailure), count: 4))
        }))
        await service.setEnabled(true, hosts: [])
        try await waitForDrain { sleeper.pendingBackoffCount() == 1 }
        let fresh = PingResult.success(hostID: UUID(), latency: .milliseconds(2), timestamp: base.addingTimeInterval(1))
        try await CloudSyncingHistoryStore(destination: history, service: service).appendAndWait([fresh])
        XCTAssertTrue(sleeper.releaseNext())
        try await waitForDrain { (try? await history.unsyncedSampleIDs(matching: [fresh.id]).isEmpty) == true }
        let pending = try await history.unsyncedSamples(limit: 400)
        XCTAssertEqual(Set(pending.map(\.id)), Set(deferred.map(\.id)))
        await service.setEnabled(false, hosts: [])
    }

    func testExplicitFlushPreservesFreshPrefixAcrossAnotherFullDeferredPage() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = SQLiteHistoryStore(url: directory.appendingPathComponent("History.sqlite"))
        let boundary = DrainHardeningBoundary()
        let sleeper = GatedBackoffRecordingSleeper()
        defer { sleeper.cancelAll() }
        let service = makeService(history: history, boundary: boundary, sleep: { try await sleeper.sleep(for: $0) })
        let base = Date()
        let deferred = (0..<600).map {
            PingResult.success(hostID: UUID(), latency: .milliseconds(1), timestamp: base.addingTimeInterval(-Double($0)))
        }
        try await history.appendAndWait(deferred)
        await boundary.setFailures(Dictionary(uniqueKeysWithValues: deferred.map {
            ($0.id, Array(repeating: CKError(.permissionFailure), count: 4))
        }))
        await service.setEnabled(true, hosts: [])
        try await waitForDrain { sleeper.pendingBackoffCount() == 1 }
        let fresh = PingResult.success(hostID: UUID(), latency: .milliseconds(2), timestamp: base.addingTimeInterval(1))
        try await CloudSyncingHistoryStore(destination: history, service: service).appendAndWait([fresh])

        _ = await service.uploadSamples([])

        let batchesBeforeContinuation = await boundary.sampleBatches()
        XCTAssertEqual(batchesBeforeContinuation.map(\.count), [300, 300])
        try await waitForDrain { sleeper.pendingBackoffCount() == 1 }
        XCTAssertTrue(sleeper.releaseNext())
        do {
            try await waitForDrain { (try? await history.unsyncedSampleIDs(matching: [fresh.id]).isEmpty) == true }
        } catch {
            XCTFail("fresh sample was not acknowledged after the explicit flush and its continuation")
            throw error
        }
        let pending = try await history.unsyncedSamples(limit: 700)
        XCTAssertEqual(Set(pending.map(\.id)), Set(deferred.map(\.id)))
        await service.setEnabled(false, hosts: [])
    }

    func testUnconfirmedDeletionPrefixDoesNotStarveLaterTombstones() async throws {
        for rejectedCount in [1, 200] {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: directory) }
            let history = SQLiteHistoryStore(url: directory.appendingPathComponent("History.sqlite"))
            let boundary = DrainHardeningBoundary()
            let sleeper = GatedBackoffRecordingSleeper()
            defer { sleeper.cancelAll() }
            let service = makeService(history: history, boundary: boundary, sleep: { try await sleeper.sleep(for: $0) })
            await service.setEnabled(true, hosts: [])
            await service.drainPendingSampleDeletions()
            let ids = try (1...201).map {
                try XCTUnwrap(UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", $0)))
            }
            let rejected = Set(ids.prefix(rejectedCount))
            await boundary.setUnconfirmedDeletionIDs(rejected)
            try await service.markSampleDeletions(ids)

            await service.drainPendingSampleDeletions()

            let pending = try await history.pendingSampleDeletions()
            let batches = await boundary.deletionBatches()
            XCTAssertEqual(pending, rejected, "positively confirmed peers must leave the durable queue")
            XCTAssertEqual(batches, [Array(ids.prefix(200)), [ids[200]]], "every original ID gets one attempt per scan")
            try await waitForDrain { sleeper.pendingBackoffCount() == 1 }
            XCTAssertEqual(sleeper.backoffDelays(), [.seconds(1)])
            XCTAssertTrue(sleeper.releaseNext())
            try await sleeper.waitForBackoffCount(2)
            let retryBatches = await boundary.deletionBatches()
            XCTAssertEqual(retryBatches.dropFirst(2).map(Set.init), [rejected])
            XCTAssertEqual(sleeper.backoffDelays(), [.seconds(1), .seconds(2)])
            await service.setEnabled(false, hosts: [])
        }
    }

    func testDeletionFailureRetriesWithCappedBackoffWithoutAnotherRequest() async throws {
        let history = DrainHardeningOutbox()
        let boundary = DrainHardeningBoundary()
        let sleeper = GatedBackoffRecordingSleeper()
        defer { sleeper.cancelAll() }
        let service = makeService(history: history, boundary: boundary, sleep: { try await sleeper.sleep(for: $0) })
        await service.setEnabled(true, hosts: [])
        await service.drainPendingSampleDeletions()
        let id = UUID()
        try await service.markSampleDeletions([id])
        await boundary.failWholeUploads(count: 8)
        await service.drainPendingSampleDeletions()

        let expected: [Duration] = [.seconds(1), .seconds(2), .seconds(4), .seconds(8), .seconds(16), .seconds(32), .seconds(60), .seconds(60)]
        for count in 1...expected.count {
            try await waitForDrain { sleeper.backoffDelays().count == count }
            let pending = try await history.pendingSampleDeletions()
            let batches = await boundary.deletionBatches()
            XCTAssertEqual(pending, [id])
            XCTAssertEqual(batches.count, count, "one bounded send is allowed per retry")
            XCTAssertEqual(sleeper.backoffDelays(), Array(expected.prefix(count)))
            XCTAssertTrue(sleeper.releaseNext())
        }
        try await waitForDrain { (try? await history.pendingSampleDeletions().isEmpty) == true }
        let batches = await boundary.deletionBatches()
        XCTAssertEqual(batches, Array(repeating: [id], count: 9))
        XCTAssertEqual(sleeper.pendingBackoffCount(), 0)
        await service.setEnabled(false, hosts: [])
    }

    func testDeletionConfirmationFailureRetriesDurableTombstoneWithoutAnotherRequest() async throws {
        let history = DrainHardeningOutbox()
        let boundary = DrainHardeningBoundary()
        let sleeper = GatedBackoffRecordingSleeper()
        defer { sleeper.cancelAll() }
        let service = makeService(history: history, boundary: boundary, sleep: { try await sleeper.sleep(for: $0) })
        await service.setEnabled(true, hosts: [])
        await service.drainPendingSampleDeletions()
        let id = UUID()
        try await service.markSampleDeletions([id])
        await history.failNextDeletionConfirmations(1)
        await service.drainPendingSampleDeletions()
        try await waitForDrain { sleeper.pendingBackoffCount() == 1 }
        let pending = try await history.pendingSampleDeletions()
        XCTAssertEqual(pending, [id])
        XCTAssertTrue(sleeper.releaseNext())
        try await waitForDrain { (try? await history.pendingSampleDeletions().isEmpty) == true }
        let batches = await boundary.deletionBatches()
        XCTAssertEqual(batches, [[id], [id]])
        XCTAssertEqual(sleeper.backoffDelays(), [.seconds(1)])
        await service.setEnabled(false, hosts: [])
    }

    func testDisablingCancelsDeletionRetryAndKeepsTombstones() async throws {
        let history = DrainHardeningOutbox()
        let boundary = DrainHardeningBoundary()
        let sleeper = GatedBackoffRecordingSleeper()
        defer { sleeper.cancelAll() }
        let service = makeService(history: history, boundary: boundary, sleep: { try await sleeper.sleep(for: $0) })
        await service.setEnabled(true, hosts: [])
        await service.drainPendingSampleDeletions()
        let id = UUID()
        try await service.markSampleDeletions([id])
        await boundary.failWholeUploads(count: 1)
        await service.drainPendingSampleDeletions()
        try await waitForDrain { sleeper.pendingBackoffCount() == 1 }

        await service.setEnabled(false, hosts: [])

        XCTAssertEqual(sleeper.pendingBackoffCount(), 0)
        XCTAssertFalse(sleeper.releaseNext())
        let pending = try await history.pendingSampleDeletions()
        let batches = await boundary.deletionBatches()
        XCTAssertEqual(pending, [id])
        XCTAssertEqual(batches, [[id]])
    }

    func testDeletionRetryFindingEmptyQueueStopsAndResetsBackoff() async throws {
        let history = DrainHardeningOutbox()
        let boundary = DrainHardeningBoundary()
        let sleeper = GatedBackoffRecordingSleeper()
        defer { sleeper.cancelAll() }
        let service = makeService(history: history, boundary: boundary, sleep: { try await sleeper.sleep(for: $0) })
        await service.setEnabled(true, hosts: [])
        await service.drainPendingSampleDeletions()
        let id = UUID()
        try await service.markSampleDeletions([id])
        await boundary.failWholeUploads(count: 1)
        await service.drainPendingSampleDeletions()
        try await waitForDrain { sleeper.pendingBackoffCount() == 1 }
        // A fetched remote deletion can acknowledge the tombstone while the
        // failed local send is waiting to retry.
        try await history.confirmSampleDeletions([id])
        XCTAssertTrue(sleeper.releaseNext())
        let emptyDrain = await TimeoutRace.run(.seconds(3)) {
            await service.drainPendingSampleDeletions()
        }
        guard case .success = emptyDrain else {
            XCTFail("the retry must finish its empty scan before another deletion is queued")
            return
        }
        let batches = await boundary.deletionBatches()
        XCTAssertEqual(batches, [[id]])
        XCTAssertEqual(sleeper.pendingBackoffCount(), 0)

        try await service.markSampleDeletions([UUID()])
        await boundary.failWholeUploads(count: 1)
        await service.drainPendingSampleDeletions()
        try await waitForDrain { sleeper.backoffDelays().count == 2 }
        XCTAssertEqual(sleeper.backoffDelays(), [.seconds(1), .seconds(1)])
        await service.setEnabled(false, hosts: [])
    }

    func testDeletionRequestedDuringFailedSendRetriesAfterBackoff() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = SQLiteHistoryStore(url: directory.appendingPathComponent("History.sqlite"))
        let boundary = DrainHardeningBoundary()
        let retrySleeper = GatedBackoffRecordingSleeper()
        defer { retrySleeper.cancelAll() }
        let service = makeService(
            history: history, boundary: boundary,
            sleep: { try await retrySleeper.sleep(for: $0) }
        )
        await service.setEnabled(true, hosts: [])
        await service.drainPendingSampleDeletions()
        let firstID = UUID()
        let secondID = UUID()
        try await service.markSampleDeletions([firstID])
        let uploadGate = ManualCloudSleeper()
        defer { uploadGate.cancelAll() }
        await boundary.setNextDeletionUploadHook { try? await uploadGate.sleep(for: .seconds(1)) }
        await boundary.failWholeUploads(count: 1)
        let firstFinished = expectation(description: "First deletion drain finishes")
        let secondFinished = expectation(description: "Second deletion drain finishes")
        let firstDrain = Task {
            await service.drainPendingSampleDeletions()
            firstFinished.fulfill()
        }
        defer { firstDrain.cancel() }
        try await uploadGate.waitForSleepStart()
        try await service.markSampleDeletions([secondID])
        let secondDrain = Task {
            await service.drainPendingSampleDeletions()
            secondFinished.fulfill()
        }
        defer { secondDrain.cancel() }
        // Keep the failing send suspended until the second caller has joined.
        try await waitForDrain { await service.sampleDeletionDrainRequested }
        XCTAssertTrue(uploadGate.releaseNext())
        try await waitForCloudCompletion([firstFinished, secondFinished])

        try await waitForDrain { !retrySleeper.backoffDelays().isEmpty }
        let beforeRetry = await boundary.deletionBatches()
        let retained = try await history.pendingSampleDeletions()
        XCTAssertEqual(beforeRetry, [[firstID]], "the handoff must wait for backoff")
        XCTAssertEqual(retained, [firstID, secondID])
        XCTAssertTrue(retrySleeper.releaseNext())
        try await waitForDrain { (try? await history.pendingSampleDeletions().isEmpty) == true }
        let afterRetry = await boundary.deletionBatches()
        XCTAssertEqual(Set(afterRetry.dropFirst().flatMap { $0 }), [firstID, secondID])
        await service.setEnabled(false, hosts: [])
    }

    func testConfirmedDeletionCannotBeRecreatedFromAnEarlierSampleSnapshot() async throws {
        let history = DrainHardeningOutbox()
        let boundary = DrainHardeningBoundary()
        let service = makeService(history: history, boundary: boundary)
        await service.setEnabled(true, hosts: [])
        await service.drainPendingSampleDeletions()
        let deleted = PingResult.success(hostID: UUID(), latency: .milliseconds(1))
        let retained = PingResult.success(hostID: UUID(), latency: .milliseconds(2))
        try await history.appendAndWait([deleted, retained])
        await history.setNextUnsyncedReadHook {
            try? await history.deleteSamples(ids: [deleted.id])
            // This completes the cloud deletion and clears its tombstone
            // before the earlier query snapshot returns to the drain.
            do { try await service.deleteSamples(ids: [deleted.id]) } catch { XCTFail("Deletion failed: \(error)") }
        }

        _ = await service.uploadSamples([])

        let deletions = await boundary.deletionBatches()
        let saves = await boundary.sampleBatches()
        let pending = await history.unsyncedIDs()
        XCTAssertEqual(deletions, [[deleted.id]])
        XCTAssertEqual(saves, [[retained.id]])
        XCTAssertTrue(pending.isEmpty)
        await service.setEnabled(false, hosts: [])
    }

    func testActivationFinishesWhileSampleDeletionSendIsSuspended() async throws {
        try await assertStartupFinishesBeforeSampleDeletion(recoveringAccount: false)
    }

    func testAccountRecoveryFinishesWhileSampleDeletionSendIsSuspended() async throws {
        try await assertStartupFinishesBeforeSampleDeletion(recoveringAccount: true)
    }

    func testActivationStartsPendingDeletionsBeforeNextSamplePage() async throws {
        try await assertPendingDeletionsStartBeforeNextSamplePage(trigger: .activation)
    }

    func testAccountRecoveryStartsPendingDeletionsBeforeNextSamplePage() async throws {
        try await assertPendingDeletionsStartBeforeNextSamplePage(trigger: .accountRecovery)
    }

    func testExplicitUploadStartsPendingDeletionsBeforeNextSamplePage() async throws {
        try await assertPendingDeletionsStartBeforeNextSamplePage(trigger: .explicitUpload)
    }

    func testFilteredSamplePageStartsPendingDeletionsBeforeNextRead() async throws {
        try await assertPendingDeletionsStartBeforeNextSamplePage(
            trigger: .explicitUpload,
            filteringFirstSnapshot: true
        )
    }

    func testFailedSampleFlushStillStartsPendingDeletions() async throws {
        let history = DrainHardeningOutbox()
        let boundary = DrainHardeningBoundary()
        let service = makeService(history: history, boundary: boundary)
        await service.setEnabled(true, hosts: [])
        await service.drainPendingSampleDeletions()
        let deletedID = UUID()
        try await service.markSampleDeletions([deletedID])
        let sample = PingResult.success(hostID: UUID(), latency: .milliseconds(1))
        try await history.appendAndWait([sample])
        await boundary.failWholeUploads(count: 1)

        let finished = XCTestExpectation(description: "Failed sample flush returns")
        let upload = Task {
            defer { finished.fulfill() }
            return await service.uploadSamples([])
        }
        registerCleanup(for: upload, service: service)
        try await waitForCloudCompletion([finished])
        let drained = await upload.value
        XCTAssertFalse(drained)
        do {
            try await waitForDrain { (try? await history.pendingSampleDeletions().isEmpty) == true }
        } catch DrainHardeningWaitError.timedOut {
            // Assert the missing deletion attempt below, after a bounded wait.
        }

        let deletions = await boundary.deletionBatches()
        let pendingDeletions = try await history.pendingSampleDeletions()
        let pendingSamples = await history.unsyncedIDs()
        XCTAssertEqual(deletions, [[deletedID]], "a failed sample flush must still schedule pending deletions")
        XCTAssertTrue(pendingDeletions.isEmpty, "confirmed deletions must leave the pending queue")
        XCTAssertEqual(pendingSamples, [sample.id], "the failed sample must remain retryable")
    }

    func testRedundantEnableCannotLeaveExpiredRetryBlockingNewSamples() async throws {
        let history = DrainHardeningOutbox()
        let boundary = DrainHardeningBoundary()
        let sleeper = GatedBackoffRecordingSleeper()
        defer { sleeper.cancelAll() }
        let service = makeService(
            history: history, boundary: boundary,
            sleep: { try await sleeper.sleep(for: $0) }
        )
        let deferred = PingResult.success(hostID: UUID(), latency: .milliseconds(1))
        let healthy = PingResult.success(hostID: UUID(), latency: .milliseconds(2))
        try await history.appendAndWait([deferred])
        await boundary.setFailures([
            deferred.id: [CKError(.networkFailure)] + Array(repeating: CKError(.permissionFailure), count: 10)
        ])
        await service.setEnabled(true, hosts: [])
        try await sleeper.waitForBackoffCount(1)

        await service.setEnabled(true, hosts: [])
        _ = await service.uploadSamples([])
        // If enable cancelled the timer there is nothing to release. If it
        // retained the old timer, let that timer reach its lifecycle guard.
        _ = sleeper.releaseNext()
        try await append([healthy], to: history, service: service)
        try await waitForDrain { await history.acknowledgedIDs().contains(healthy.id) }

        let pending = await history.unsyncedIDs()
        XCTAssertEqual(pending, [deferred.id], "permission failures must remain retryable")
        await service.setEnabled(false, hosts: [])
    }

    func testLaterDrainReachesHealthySampleBehindFullDeferredBatch() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = SQLiteHistoryStore(url: directory.appendingPathComponent("History.sqlite"))
        let boundary = DrainHardeningBoundary()
        let service = makeService(history: history, boundary: boundary)
        let base = Date()
        let deferred = (0..<300).map {
            PingResult.success(hostID: UUID(), latency: .milliseconds(1), timestamp: base.addingTimeInterval(Double($0)))
        }
        let healthy = PingResult.success(hostID: UUID(), latency: .milliseconds(2), timestamp: base.addingTimeInterval(-1))
        try await history.appendAndWait(deferred + [healthy])
        await boundary.setFailures(Dictionary(uniqueKeysWithValues: deferred.map {
            ($0.id, Array(repeating: CKError(.permissionFailure), count: 3))
        }))

        await service.setEnabled(true, hosts: [])
        let initialBatches = await boundary.sampleBatches()
        XCTAssertEqual(initialBatches.map(\.count), [300], "one pass must keep its bounded lookahead")

        _ = await service.uploadSamples([])

        let uploaded = await boundary.sampleBatches().flatMap { $0 }
        let pending = try await history.unsyncedSamples(limit: 400)
        XCTAssertTrue(uploaded.contains(healthy.id))
        XCTAssertEqual(Set(pending.map(\.id)), Set(deferred.map(\.id)))
        await service.setEnabled(false, hosts: [])
    }

    func testConcurrentDeletionDrainsCoalesceAndStopAtTheFirstFailure() async throws {
        let history = DrainHardeningOutbox()
        let boundary = DrainHardeningBoundary()
        let retrySleeper = GatedBackoffRecordingSleeper()
        defer { retrySleeper.cancelAll() }
        let service = makeService(
            history: history, boundary: boundary,
            sleep: { try await retrySleeper.sleep(for: $0) }
        )
        await service.setEnabled(true, hosts: [])
        await service.drainPendingSampleDeletions()
        let ids = (0..<501).map { _ in UUID() }
        try await service.markSampleDeletions(ids)
        let gate = ManualCloudSleeper()
        defer { gate.cancelAll() }
        await boundary.setNextDeletionUploadHook { try? await gate.sleep(for: .seconds(1)) }
        await boundary.failWholeUploads(count: 1)
        let finished = expectation(description: "Concurrent deletion drains finish")
        finished.expectedFulfillmentCount = 8
        let firstDrain = Task {
            await service.drainPendingSampleDeletions()
            finished.fulfill()
        }
        defer { firstDrain.cancel() }
        try await gate.waitForSleepStart()
        // Start joiners after the owner enters its send. Otherwise startup
        // can clear every caller's request before this test observes the bit.
        let joiningDrains = (0..<7).map { _ in Task {
            await service.drainPendingSampleDeletions()
            finished.fulfill()
        } }
        defer { joiningDrains.forEach { $0.cancel() } }
        try await waitForDrain { await service.sampleDeletionDrainRequested }
        XCTAssertTrue(gate.releaseNext())
        try await retrySleeper.waitForBackoffCount(1)
        let failedBatches = await boundary.deletionBatches()
        XCTAssertEqual(failedBatches.map(\.count), [200], "failure must park the entire deletion drain")

        XCTAssertTrue(retrySleeper.releaseNext())
        try await waitForCloudCompletion([finished])
        try await waitForDrain { (try? await history.pendingSampleDeletions().isEmpty) == true }
        let recoveredBatches = await boundary.deletionBatches()
        XCTAssertEqual(recoveredBatches.dropFirst().map(\.count), [200, 200, 101])
        XCTAssertEqual(Set(recoveredBatches.dropFirst().flatMap { $0 }), Set(ids))
        await service.setEnabled(false, hosts: [])
    }

    func testMirroredPruneRetainsSQLiteRowsWhenEnumerationFailsThenStorageRecovers() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("History.sqlite")
        let recovery = PruneEnumerationRecovery(url: url)
        let history = SQLiteHistoryStore(url: url, logger: { recovery.record($0) })
        let now = Date()
        let expired = PingResult.success(
            hostID: UUID(), latency: .milliseconds(1), timestamp: now.addingTimeInterval(-100)
        )
        let recent = PingResult.success(hostID: expired.hostID, latency: .milliseconds(2), timestamp: now)
        try await history.appendAndWait([expired, recent])
        let suite = "CloudSyncPruneReadFailure.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: PingScopeCloudSyncPreference.enabledKey)
        let service = PingScopeCloudSyncService(
            historyStore: history, hostStore: DrainHardeningHostStore(hosts: []),
            boundary: DrainHardeningBoundary(), recordBuilder: DefaultCloudSyncRecordBuilder(),
            registrySuiteName: suite
        )
        registerCleanup(for: service)
        let wrapper = CloudSyncingHistoryStore(destination: history, service: service)
        // Exercise the supported wrapper composition without a separate
        // retention handler. The logger repairs the failed SQLite read before
        // an unmirrored fallback could successfully delete the remaining rows.
        try executeDrainHistorySQL("ALTER TABLE ping_samples RENAME TO hidden_ping_samples;", at: url)
        await wrapper.prune(olderThan: now.addingTimeInterval(-10))

        XCTAssertEqual(recovery.failureCount, 1)
        XCTAssertNil(recovery.repairError)
        let retained = await history.samples(hostID: expired.hostID, since: .distantPast, limit: 10)
        let pendingAfterFailure = try await history.pendingSampleDeletions()
        XCTAssertEqual(Set(retained.map(\.id)), [expired.id, recent.id])
        XCTAssertTrue(pendingAfterFailure.isEmpty, "failed enumeration must leave the local rows retryable")

        await wrapper.prune(olderThan: now.addingTimeInterval(-10))
        let afterRetry = await history.samples(hostID: expired.hostID, since: .distantPast, limit: 10)
        let pendingAfterRetry = try await history.pendingSampleDeletions()
        XCTAssertEqual(afterRetry.map(\.id), [recent.id])
        XCTAssertEqual(pendingAfterRetry, [expired.id], "the recovered read must queue the exact deletion")
    }

    func testProductionHistoryWrappersPreserveStreamingDigestReads() async {
        struct StreamingStore: PingHistoryStore {
            let row: HistoryWeeklyDigestSample
            func append(_ result: PingResult) async {}
            func prune(olderThan cutoff: Date) async {}
            func deleteAll() async {}
            func samples(hostID: UUID, since: Date, limit: Int) async -> [PingResult] { [] }
            func latestSamples(hostID: UUID, since: Date, limit: Int) async -> [PingResult] { [] }
            func weeklyDigestSamples(hostIDs: [UUID], since: Date, through: Date) async -> [HistoryWeeklyDigestSample] {
                XCTFail("Reading a digest through a wrapper must not materialize the whole week")
                return []
            }
            func weeklyDigestSampleStream(hostIDs: [UUID], since: Date, through: Date) -> AsyncStream<HistoryWeeklyDigestSample> {
                AsyncStream { $0.yield(row); $0.finish() }
            }
            func forEachWeeklyDigestSample(
                hostIDs: [UUID], since: Date, through: Date,
                onSample: @escaping @Sendable (HistoryWeeklyDigestSample) -> Void
            ) async {
                if hostIDs == [row.hostID], since <= row.timestamp, row.timestamp <= through { onSample(row) }
            }
        }
        let row = HistoryWeeklyDigestSample(.success(hostID: UUID(), latency: .milliseconds(8)))
        let history = StreamingStore(row: row)
        let service = makeService(history: history, boundary: DrainHardeningBoundary())
        let wrapped: any PingHistoryStore = NetworkCapturedHistoryStore(
            destination: CloudSyncingHistoryStore(destination: history, service: service),
            networkCaptureStore: NetworkCaptureSnapshotStore()
        )
        let (observed, receiver) = AsyncStream<HistoryWeeklyDigestSample>.makeStream()
        await wrapped.forEachWeeklyDigestSample(hostIDs: [row.hostID], since: row.timestamp, through: row.timestamp) {
            receiver.yield($0)
        }
        receiver.finish()
        let fromCallback = await observed.first { _ in true }
        let fromStream = await wrapped.weeklyDigestSampleStream(
            hostIDs: [row.hostID], since: row.timestamp, through: row.timestamp
        ).first { _ in true }
        XCTAssertEqual(fromCallback, row)
        XCTAssertEqual(fromStream, row)
    }

    func testMirroredPruneKeepsFallbackForStoresWithoutEnumeration() async throws {
        let history = DrainHardeningOutbox()
        let service = makeService(history: history, boundary: DrainHardeningBoundary())
        await service.setEnabled(true, hosts: [])
        // This lightweight store uses PingHistoryStore's default sampleIDs.
        await CloudSyncingHistoryStore(destination: history, service: service).prune(olderThan: Date())
        let pruneCount = await history.pruneCount()
        XCTAssertEqual(pruneCount, 1)
        await service.setEnabled(false, hosts: [])
    }

    func testHistoryPruneReturnsWhileCloudDeletionIsSuspended() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let history = SQLiteHistoryStore(url: directory.appendingPathComponent("History.sqlite"))
        let boundary = DrainHardeningBoundary()
        let suite = "CloudSyncPrune.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let service = PingScopeCloudSyncService(
            historyStore: history, hostStore: DrainHardeningHostStore(hosts: []), boundary: boundary,
            recordBuilder: DefaultCloudSyncRecordBuilder(), registrySuiteName: suite
        )
        registerCleanup(for: service)
        await service.setEnabled(true, hosts: [])
        await service.drainPendingSampleDeletions()
        let old = PingResult.success(hostID: UUID(), latency: .milliseconds(1), timestamp: Date().addingTimeInterval(-100))
        try await history.appendAndWait([old])
        let gate = ManualCloudSleeper()
        defer { gate.cancelAll() }
        await boundary.setNextDeletionUploadHook { try? await gate.sleep(for: .seconds(1)) }
        let returned = AsyncFirstResult<Bool>()
        let finished = expectation(description: "History prune finishes")
        let wrapper = CloudSyncingHistoryStore(destination: history, service: service)
        let prune = Task {
            await wrapper.prune(olderThan: Date())
            await returned.finish(true)
            finished.fulfill()
        }
        defer { prune.cancel() }
        try await gate.waitForSleepStart()
        let completedLocally = await withTaskGroup(of: Bool.self) { group in
            group.addTask { (try? await returned.value()) ?? false }
            group.addTask { try? await Task.sleep(for: .milliseconds(200)); return false }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
        XCTAssertTrue(completedLocally)
        let pending = try await history.pendingSampleDeletions()
        let rows = await history.samples(hostID: old.hostID, since: .distantPast, limit: 10)
        XCTAssertEqual(pending, [old.id])
        XCTAssertTrue(rows.isEmpty)
        XCTAssertTrue(gate.releaseNext())
        try await waitForCloudCompletion([finished])
        await service.drainPendingSampleDeletions()
        await service.setEnabled(false, hosts: [])
    }

    func testQuotaFailureKeepsBackoffWhenSamplesArriveDuringAndAfterUpload() async throws {
        let history = DrainHardeningOutbox()
        let boundary = DrainHardeningBoundary()
        let sleeper = ManualCloudSleeper()
        defer { sleeper.cancelAll() }
        let service = makeService(history: history, boundary: boundary, sleep: { try await sleeper.sleep(for: $0) })
        let sample = PingResult.success(hostID: UUID(), latency: .milliseconds(1))
        try await history.appendAndWait([sample])
        await boundary.setFailures([sample.id: [CKError(.quotaExceeded)]])
        await boundary.setNextSampleUploadHook {
            try? await history.appendAndWait([.success(hostID: UUID(), latency: .milliseconds(2))])
            await service.samplesDidBecomeDurable()
        }
        await service.setEnabled(true, hosts: [])
        try await sleeper.waitForSleepStart()
        await service.samplesDidBecomeDurable()
        let batches = await boundary.sampleBatches()
        XCTAssertEqual(batches.count, 1)
        XCTAssertEqual(sleeper.pendingDelays(), [.seconds(1)])
        XCTAssertTrue(sleeper.releaseNext())
        try await history.waitForUnsyncedQueueToEmpty()
        await service.setEnabled(false, hosts: [])
    }

    func testLegacySampleTombstonesMigrateOnlyAfterDurableReadback() async throws {
        let suite = "CloudSyncLegacyDeletion.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let blocker = directory.appendingPathComponent("blocked")
        try Data().write(to: blocker)
        let store = SQLiteHistoryStore(url: blocker.appendingPathComponent("History.sqlite"))
        let id = UUID()
        let key = "PingScope.CloudSync.PendingSampleDeletions"
        defaults.set([id.uuidString], forKey: key)
        let boundary = DrainHardeningBoundary()
        await boundary.setAvailability(.unavailable)
        let service = PingScopeCloudSyncService(
            historyStore: store, hostStore: DrainHardeningHostStore(hosts: []),
            boundary: boundary, recordBuilder: DefaultCloudSyncRecordBuilder(), registrySuiteName: suite
        )
        registerCleanup(for: service)
        await service.setEnabled(true, hosts: [])
        XCTAssertEqual(defaults.stringArray(forKey: key), [id.uuidString])
        let status = await service.status()
        XCTAssertEqual(status, .off)

        try FileManager.default.removeItem(at: blocker)
        await service.setEnabled(true, hosts: [])
        let migrated = try await SQLiteHistoryStore(url: blocker.appendingPathComponent("History.sqlite")).pendingSampleDeletions()
        XCTAssertEqual(migrated, [id])
        XCTAssertNil(defaults.object(forKey: key))
        await service.setEnabled(false, hosts: [])
    }

    func testEntireDeferredBatchStopsWithoutScanningTheBacklog() async throws {
        let history = DrainHardeningOutbox()
        let boundary = DrainHardeningBoundary()
        let service = makeService(history: history, boundary: boundary)
        let samples = (0..<750).map { _ in PingResult.success(hostID: UUID(), latency: .milliseconds(1)) }
        try await history.appendAndWait(samples)
        await boundary.setFailures(Dictionary(uniqueKeysWithValues: samples.map { ($0.id, [CKError(.permissionFailure)]) }))
        await service.setEnabled(true, hosts: [])
        let batches = await boundary.sampleBatches()
        let pending = await history.unsyncedIDs()
        XCTAssertEqual(batches.map(\.count), [300])
        XCTAssertEqual(pending.count, 750)

        await boundary.setFailures([:])
        _ = await service.uploadSamples([])
        let remaining = await history.unsyncedIDs()
        XCTAssertTrue(remaining.isEmpty, "recovery must retry the parked rows")
        await service.setEnabled(false, hosts: [])
    }

    func testPausedPreferredSyncStillQueuesSampleDeletions() async throws {
        let suite = "CloudSyncPausedDeletion.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: PingScopeCloudSyncPreference.enabledKey)
        let boundary = DrainHardeningBoundary()
        let service = PingScopeCloudSyncService(
            historyStore: DrainHardeningOutbox(), hostStore: DrainHardeningHostStore(hosts: []),
            boundary: boundary, recordBuilder: DefaultCloudSyncRecordBuilder(), registrySuiteName: suite
        )
        registerCleanup(for: service)
        await service.setEnabled(false, hosts: [])
        let id = UUID()
        try await service.markSampleDeletions([id])
        let before = await boundary.deletionBatches()
        XCTAssertTrue(before.isEmpty)
        await service.setEnabled(true, hosts: [])
        await service.drainPendingSampleDeletions()
        let after = await boundary.deletionBatches()
        XCTAssertTrue(after.flatMap { $0 }.contains(id))
        defaults.set(false, forKey: PingScopeCloudSyncPreference.enabledKey)
        await service.setEnabled(false, hosts: [])
    }

    func testTrickledDurableSamplesAccumulateIntoOneDrainBatch() async throws {
        let history = DrainHardeningOutbox()
        let boundary = DrainHardeningBoundary()
        let sleeper = ManualCloudSleeper()
        defer { sleeper.cancelAll() }
        let service = makeService(
            history: history,
            boundary: boundary,
            sleep: { duration in try await sleeper.sleep(for: duration) }
        )
        let samples = (0..<3).map { offset in
            PingResult.success(hostID: UUID(), latency: .milliseconds(Double(offset + 1)))
        }

        await service.setEnabled(true, hosts: [])
        for sample in samples {
            try await history.appendAndWait([sample])
            await service.samplesDidBecomeDurable()
        }
        try await sleeper.waitForSleepStart()
        XCTAssertEqual(sleeper.pendingDelays(), [.milliseconds(10)])
        XCTAssertTrue(sleeper.releaseNext())
        try await boundary.waitForSampleBatchCount(1)
        try await history.waitForUnsyncedQueueToEmpty()

        let batches = await boundary.sampleBatches()
        XCTAssertEqual(batches.count, 1)
        XCTAssertEqual(Set(batches[0]), Set(samples.map(\.id)))
        await service.setEnabled(false, hosts: [])
    }

    func testUnknownSampleWithShortRetryAfterWaitsAtLeastDefaultRetryDelay() async throws {
        let history = DrainHardeningOutbox()
        let boundary = DrainHardeningBoundary()
        let sleeper = ManualCloudSleeper()
        defer { sleeper.cancelAll() }
        let service = makeService(
            history: history,
            boundary: boundary,
            sleep: { duration in try await sleeper.sleep(for: duration) }
        )
        let shortRetryAfter = PingResult.success(hostID: UUID(), latency: .milliseconds(3))
        let unknown = PingResult.success(hostID: UUID(), latency: .milliseconds(4))
        await boundary.setFailures([
            shortRetryAfter.id: [CKError(.networkFailure, userInfo: [CKErrorRetryAfterKey: 0.01])]
        ])
        await boundary.setUnknownSampleIDs([unknown.id])

        await service.setEnabled(true, hosts: [])
        try await history.appendAndWait([shortRetryAfter, unknown])
        _ = await service.uploadSamples([shortRetryAfter, unknown])
        try await sleeper.waitForSleepStart()

        XCTAssertEqual(sleeper.pendingDelays(), [.seconds(1)])
        await service.setEnabled(false, hosts: [])
    }

    func testFailedOutboxReadRetriesWithBackoffWithoutAnotherSample() async throws {
        try await checkOutboxReadBackoff(duringValidation: false)
    }

    func testFailedOutboxValidationRetriesBeforeSubmittingTheBatch() async throws {
        try await checkOutboxReadBackoff(duringValidation: true)
    }

    private func checkOutboxReadBackoff(duringValidation: Bool) async throws {
        let history = DrainHardeningOutbox()
        let boundary = DrainHardeningBoundary()
        let sleeper = RecordingCloudSleeper()
        let service = makeService(
            history: history, boundary: boundary,
            sleep: { try await sleeper.sleep(for: $0) }
        )
        await service.setEnabled(true, hosts: [])
        let sample = PingResult.success(hostID: UUID(), latency: .milliseconds(3))
        try await history.appendAndWait([sample])
        await history.failNextReads(2, duringValidation: duringValidation)
        _ = await service.uploadSamples([sample])
        try await history.waitForUnsyncedQueueToEmpty()
        let batches = await boundary.sampleBatches()
        let delays = await sleeper.delays()
        XCTAssertEqual(delays, [.seconds(1), .seconds(2)])
        XCTAssertEqual(batches, [[sample.id]])
        await service.setEnabled(false, hosts: [])
    }

    func testLocalAcknowledgementRetriesWithoutResendingOrAnotherAppend() async throws {
        let history = DrainHardeningOutbox()
        let boundary = DrainHardeningBoundary()
        let sleeper = RecordingCloudSleeper()
        let service = makeService(
            history: history, boundary: boundary,
            sleep: { try await sleeper.sleep(for: $0) }
        )
        await service.setEnabled(true, hosts: [])
        let sample = PingResult.success(hostID: UUID(), latency: .milliseconds(3))
        try await history.appendAndWait([sample])
        await history.failNextMarkAttempts(6)
        _ = await service.uploadSamples([sample])
        try await history.waitForUnsyncedQueueToEmpty()
        let batches = await boundary.sampleBatches()
        let delays = await sleeper.delays()
        XCTAssertEqual(delays, [.seconds(1), .seconds(2)])
        XCTAssertEqual(batches, [[sample.id]])
        await service.setEnabled(false, hosts: [])
    }

    func testFallbackRetryDelayWidensExponentially() async throws {
        let history = DrainHardeningOutbox()
        let boundary = DrainHardeningBoundary()
        let sleeper = RecordingCloudSleeper()
        let service = makeService(
            history: history,
            boundary: boundary,
            sleep: { duration in try await sleeper.sleep(for: duration) }
        )
        let sample = PingResult.success(hostID: UUID(), latency: .milliseconds(5))
        await boundary.setFailures([
            sample.id: [
                CKError(.networkUnavailable),
                CKError(.networkUnavailable),
                CKError(.networkUnavailable)
            ]
        ])

        await service.setEnabled(true, hosts: [])
        try await history.appendAndWait([sample])
        _ = await service.uploadSamples([sample])
        try await sleeper.waitForDelayCount(3)

        let delays = await sleeper.delays()
        XCTAssertEqual(delays, [.seconds(1), .seconds(2), .seconds(4)])
        await service.setEnabled(false, hosts: [])
    }

    func testDurableAppendsDuringPersistentFailureDoNotResetExponentialBackoff() async throws {
        let history = DrainHardeningOutbox()
        let boundary = DrainHardeningBoundary()
        let sleeper = GatedBackoffRecordingSleeper()
        defer { sleeper.cancelAll() }
        let service = makeService(
            history: history,
            boundary: boundary,
            sleep: { duration in try await sleeper.sleep(for: duration) }
        )
        let poison = PingResult.success(hostID: UUID(), latency: .milliseconds(5))
        await boundary.setFailures([
            poison.id: Array(repeating: CKError(.requestRateLimited), count: 8)
        ])

        await service.setEnabled(true, hosts: [])
        try await history.appendAndWait([poison])
        _ = await service.uploadSamples([poison])
        try await sleeper.waitForBackoffCount(1)

        for expectedCount in 2...7 {
            let fresh = PingResult.success(hostID: UUID(), latency: .milliseconds(Double(expectedCount)))
            try await history.appendAndWait([fresh])
            await service.samplesDidBecomeDurable()
            let batchesBeforeRetry = await boundary.sampleBatches()
            XCTAssertEqual(batchesBeforeRetry.count, expectedCount - 1)
            XCTAssertTrue(sleeper.releaseNext())
            try await sleeper.waitForBackoffCount(expectedCount)
        }

        let delays = sleeper.backoffDelays()
        XCTAssertEqual(
            delays,
            [.seconds(1), .seconds(2), .seconds(4), .seconds(8), .seconds(16), .seconds(32), .seconds(60)]
        )
        await service.setEnabled(false, hosts: [])
    }

    func testShortServerRetryAfterCannotBypassExponentialFallback() async throws {
        let history = DrainHardeningOutbox()
        let boundary = DrainHardeningBoundary()
        let sleeper = ManualCloudSleeper()
        defer { sleeper.cancelAll() }
        let service = makeService(
            history: history,
            boundary: boundary,
            sleep: { duration in try await sleeper.sleep(for: duration) }
        )
        let sample = PingResult.success(hostID: UUID(), latency: .milliseconds(4))
        await boundary.setFailures([
            sample.id: [CKError(.requestRateLimited, userInfo: [CKErrorRetryAfterKey: 0.01])]
        ])

        await service.setEnabled(true, hosts: [])
        try await history.appendAndWait([sample])
        _ = await service.uploadSamples([sample])
        try await sleeper.waitForSleepStart()

        XCTAssertEqual(sleeper.pendingDelays(), [.seconds(1)])
        await service.setEnabled(false, hosts: [])
    }

    func testInjectedSleeperCapsFallbackRetryAtSixtySeconds() async throws {
        let history = DrainHardeningOutbox()
        let boundary = DrainHardeningBoundary()
        let sleeper = RecordingCloudSleeper()
        let service = makeService(
            history: history,
            boundary: boundary,
            sleep: { duration in try await sleeper.sleep(for: duration) }
        )
        let sample = PingResult.success(hostID: UUID(), latency: .milliseconds(5))
        await boundary.setFailures([
            sample.id: Array(repeating: CKError(.networkUnavailable), count: 7)
        ])

        await service.setEnabled(true, hosts: [])
        try await history.appendAndWait([sample])
        _ = await service.uploadSamples([sample])
        try await sleeper.waitForDelayCount(7)

        let delays = await sleeper.delays()
        XCTAssertEqual(delays, [.seconds(1), .seconds(2), .seconds(4), .seconds(8), .seconds(16), .seconds(32), .seconds(60)])
        await service.setEnabled(false, hosts: [])
    }

    func testSampleDrainSplitsThreeHundredOneSamplesIntoTwoBatches() async throws {
        let history = DrainHardeningOutbox()
        let boundary = DrainHardeningBoundary()
        let service = makeService(history: history, boundary: boundary)
        let samples = (0..<301).map { index in
            PingResult.success(hostID: UUID(), latency: .milliseconds(Double(index + 1)))
        }

        await service.setEnabled(true, hosts: [])
        try await history.appendAndWait(samples)
        _ = await service.uploadSamples(samples)

        let batches = await boundary.sampleBatches()
        XCTAssertEqual(batches.map(\.count), [300, 1])
        XCTAssertEqual(batches.flatMap { $0 }, samples.map(\.id))
        await service.setEnabled(false, hosts: [])
    }

    func testMixedRetryAfterMetadataHonorsTheLongestServerDelay() async throws {
        let history = DrainHardeningOutbox()
        let boundary = DrainHardeningBoundary()
        let sleeper = RecordingCloudSleeper()
        let service = makeService(
            history: history,
            boundary: boundary,
            sleep: { duration in try await sleeper.sleep(for: duration) }
        )
        let shorterDelay = PingResult.success(hostID: UUID(), latency: .milliseconds(3))
        let longerDelay = PingResult.success(hostID: UUID(), latency: .milliseconds(4))
        let fallbackDelay = PingResult.success(hostID: UUID(), latency: .milliseconds(5))
        await boundary.setFailures([
            shorterDelay.id: [CKError(.networkFailure, userInfo: [CKErrorRetryAfterKey: 1.0])],
            longerDelay.id: [CKError(.requestRateLimited, userInfo: [CKErrorRetryAfterKey: 5.0])],
            fallbackDelay.id: [CKError(.networkUnavailable)]
        ])

        await service.setEnabled(true, hosts: [])
        try await history.appendAndWait([shorterDelay, longerDelay, fallbackDelay])
        _ = await service.uploadSamples([shorterDelay, longerDelay, fallbackDelay])
        try await waitForDrain { await history.unsyncedIDs().isEmpty }

        let delays = await sleeper.delays()
        XCTAssertEqual(delays.first, .seconds(5))
        await service.setEnabled(false, hosts: [])
    }

    func testAccountLossCancelsPendingRetryBeforeRecoveryCompletes() async throws {
        let history = DrainHardeningOutbox()
        let boundary = DrainHardeningBoundary()
        let sleeper = ManualCloudSleeper()
        defer { sleeper.cancelAll() }
        let service = makeService(
            history: history,
            boundary: boundary,
            sleep: { duration in try await sleeper.sleep(for: duration) }
        )
        let sample = PingResult.success(hostID: UUID(), latency: .milliseconds(5))
        await boundary.setFailures([
            sample.id: [CKError(.networkFailure, userInfo: [CKErrorRetryAfterKey: 5.0])]
        ])

        await service.setEnabled(true, hosts: [])
        try await history.appendAndWait([sample])
        _ = await service.uploadSamples([sample])
        try await sleeper.waitForSleepStart()

        await boundary.setAvailability(.unavailable)
        await boundary.emitAccountChange()

        let status = await service.status()
        let batches = await boundary.sampleBatches()
        let unsyncedIDs = await history.unsyncedIDs()
        XCTAssertEqual(sleeper.pendingDelays(), [])
        XCTAssertEqual(status, .accountUnavailable)
        XCTAssertEqual(batches, [[sample.id]])
        XCTAssertEqual(unsyncedIDs, [sample.id])
        await service.setEnabled(false, hosts: [])
    }

    func testFreshDurableSignalDuringSuspendedUploadPreservesServerRetryDelay() async throws {
        let history = DrainHardeningOutbox()
        let boundary = SuspendedRetryBoundary()
        let sleeper = ManualCloudSleeper()
        defer { sleeper.cancelAll() }
        let service = PingScopeCloudSyncService(
            historyStore: history,
            hostStore: DrainHardeningHostStore(hosts: []),
            boundary: boundary,
            recordBuilder: DefaultCloudSyncRecordBuilder(),
            registrySuiteName: "CloudSyncSuspendedRetry-\(UUID().uuidString)",
            sleep: { duration in try await sleeper.sleep(for: duration) }
        )
        registerCleanup(for: service)
        let first = PingResult.success(hostID: UUID(), latency: .milliseconds(3))
        let fresh = PingResult.success(hostID: UUID(), latency: .milliseconds(4))

        await service.setEnabled(true, hosts: [])
        try await history.appendAndWait([first])
        let finished = expectation(description: "Initial sample upload finishes")
        let initialUpload = Task {
            _ = await service.uploadSamples([first])
            finished.fulfill()
        }
        defer { initialUpload.cancel() }
        try await boundary.waitForFirstUpload()

        try await history.appendAndWait([fresh])
        await service.samplesDidBecomeDurable()
        await boundary.releaseFirstUpload()
        try await waitForCloudCompletion([finished])
        try await sleeper.waitForSleepStart()

        let batches = await boundary.sampleBatches()
        XCTAssertEqual(batches, [[first.id]])
        XCTAssertEqual(sleeper.pendingDelays(), [.seconds(5)])
        XCTAssertTrue(sleeper.releaseNext())
        try await history.waitForUnsyncedQueueToEmpty()
        let retried = await boundary.sampleBatches()
        XCTAssertEqual(retried, [[first.id], [first.id, fresh.id]])
        await service.setEnabled(false, hosts: [])
    }

    func testPermanentRecordFailureIsTerminalWhileHealthyRecordIsConfirmed() async throws {
        let history = DrainHardeningOutbox()
        let boundary = DrainHardeningBoundary()
        let service = makeService(history: history, boundary: boundary)
        let healthy = PingResult.success(hostID: UUID(), latency: .milliseconds(3))
        let poison = PingResult.success(hostID: UUID(), latency: .milliseconds(4))
        await boundary.setFailures([poison.id: [CKError(.invalidArguments)]])

        await service.setEnabled(true, hosts: [])
        try await append([healthy, poison], to: history, service: service)
        try await waitForDrain { await history.unsyncedIDs().isEmpty }

        let batches = await boundary.sampleBatches()
        let acknowledgedIDs = await history.acknowledgedIDs()
        XCTAssertEqual(batches, [[healthy.id, poison.id]])
        XCTAssertEqual(Set(acknowledgedIDs), Set([healthy.id, poison.id]))
        await service.setEnabled(false, hosts: [])
    }

    func testTransientPartialFailureRetriesAfterBoundedRetryAfterWithoutAppend() async throws {
        let history = DrainHardeningOutbox()
        let boundary = DrainHardeningBoundary()
        let sleeper = RecordingCloudSleeper()
        let service = makeService(
            history: history,
            boundary: boundary,
            sleep: { duration in try await sleeper.sleep(for: duration) }
        )
        let healthy = PingResult.success(hostID: UUID(), latency: .milliseconds(3))
        let delayed = PingResult.success(hostID: UUID(), latency: .milliseconds(4))
        let retryAfter = 0.03
        await boundary.setFailures([
            delayed.id: [CKError(.networkFailure, userInfo: [CKErrorRetryAfterKey: retryAfter])]
        ])

        await service.setEnabled(true, hosts: [])
        try await history.appendAndWait([healthy, delayed])
        _ = await service.uploadSamples([healthy, delayed])
        try await sleeper.waitForDelayCount(1)
        _ = await service.uploadSamples([])

        let batches = await boundary.sampleBatches()
        XCTAssertEqual(Set(batches[0]), Set([healthy.id, delayed.id]))
        XCTAssertEqual(batches[1], [delayed.id])
        let delays = await sleeper.delays()
        XCTAssertEqual(delays, [.seconds(1)])
        await service.setEnabled(false, hosts: [])
    }

    func testAccountTemporarilyUnavailableWaitsForAccountRecoveryInsteadOfPolling() async throws {
        let history = DrainHardeningOutbox()
        let boundary = DrainHardeningBoundary()
        let sleeper = ManualCloudSleeper()
        defer { sleeper.cancelAll() }
        let service = makeService(
            history: history,
            boundary: boundary,
            sleep: { duration in try await sleeper.sleep(for: duration) }
        )
        let sample = PingResult.success(hostID: UUID(), latency: .milliseconds(4))
        await boundary.setFailures([
            sample.id: [CKError(.accountTemporarilyUnavailable)]
        ])

        await service.setEnabled(true, hosts: [])
        try await history.appendAndWait([sample])
        _ = await service.uploadSamples([sample])

        let batches = await boundary.sampleBatches()
        let unsyncedIDs = await history.unsyncedIDs()
        XCTAssertEqual(batches, [[sample.id]])
        XCTAssertEqual(unsyncedIDs, [sample.id])
        XCTAssertEqual(sleeper.pendingDelays(), [])
        await service.setEnabled(false, hosts: [])
    }

    func testOperationCancelledRecordRemainsInOutboxWithoutImmediateRetry() async throws {
        let history = DrainHardeningOutbox()
        let boundary = DrainHardeningBoundary()
        let sleeper = ManualCloudSleeper()
        defer { sleeper.cancelAll() }
        let service = makeService(
            history: history,
            boundary: boundary,
            sleep: { duration in try await sleeper.sleep(for: duration) }
        )
        let sample = PingResult.success(hostID: UUID(), latency: .milliseconds(4))
        await boundary.setFailures([
            sample.id: [CKError(.operationCancelled)]
        ])

        await service.setEnabled(true, hosts: [])
        try await history.appendAndWait([sample])
        _ = await service.uploadSamples([sample])

        let batches = await boundary.sampleBatches()
        let unsyncedIDs = await history.unsyncedIDs()
        XCTAssertEqual(batches, [[sample.id]])
        XCTAssertEqual(unsyncedIDs, [sample.id])
        XCTAssertEqual(sleeper.pendingDelays(), [])
        await service.setEnabled(false, hosts: [])
    }

    func testDeferredRecordFailureStillAcknowledgesHealthyRecordsInTheBatch() async throws {
        let history = DrainHardeningOutbox()
        let boundary = DrainHardeningBoundary()
        let service = makeService(history: history, boundary: boundary)
        let healthy = PingResult.success(hostID: UUID(), latency: .milliseconds(3))
        let deferred = PingResult.success(hostID: UUID(), latency: .milliseconds(4))
        await boundary.setFailures([deferred.id: [CKError(.operationCancelled)]])

        await service.setEnabled(true, hosts: [])
        try await append([healthy, deferred], to: history, service: service)
        try await waitForDrain { await history.unsyncedIDs() == [deferred.id] }

        let batches = await boundary.sampleBatches()
        let acknowledgedIDs = await history.acknowledgedIDs()
        XCTAssertEqual(batches, [[healthy.id, deferred.id]])
        XCTAssertEqual(acknowledgedIDs, [healthy.id])
        await service.setEnabled(false, hosts: [])
    }

    func testOneSecondRetryAfterIsNotCollapsedToSubsecondBackoff() async throws {
        let history = DrainHardeningOutbox()
        let boundary = DrainHardeningBoundary()
        let sleeper = RecordingCloudSleeper()
        let service = makeService(
            history: history,
            boundary: boundary,
            sleep: { duration in try await sleeper.sleep(for: duration) }
        )
        let sample = PingResult.success(hostID: UUID(), latency: .milliseconds(4))
        await boundary.setFailures([
            sample.id: [CKError(.networkFailure, userInfo: [CKErrorRetryAfterKey: 1.0])]
        ])

        await service.setEnabled(true, hosts: [])
        try await history.appendAndWait([sample])
        _ = await service.uploadSamples([sample])
        try await sleeper.waitForDelayCount(1)

        let delays = await sleeper.delays()
        XCTAssertEqual(delays, [.seconds(1)])
        await service.setEnabled(false, hosts: [])
    }

    func testWholeOperationFailureWithoutCloudKitRetryMetadataLeavesOutboxUntouched() async throws {
        let history = DrainHardeningOutbox()
        let boundary = DrainHardeningBoundary()
        let service = makeService(history: history, boundary: boundary)
        let sample = PingResult.success(hostID: UUID(), latency: .milliseconds(4))

        await service.setEnabled(true, hosts: [])
        await boundary.failWholeUploads(count: 1)
        try await history.appendAndWait([sample])
        _ = await service.uploadSamples([sample])

        let batches = await boundary.sampleBatches()
        let unsyncedIDs = await history.unsyncedIDs()
        XCTAssertEqual(batches, [[sample.id]])
        XCTAssertEqual(unsyncedIDs, [sample.id])
        await service.setEnabled(false, hosts: [])
    }

    func testDisablingCancelsScheduledRetry() async throws {
        let history = DrainHardeningOutbox()
        let boundary = DrainHardeningBoundary()
        let sleeper = ManualCloudSleeper()
        defer { sleeper.cancelAll() }
        let service = makeService(
            history: history,
            boundary: boundary,
            sleep: { duration in try await sleeper.sleep(for: duration) }
        )
        let sample = PingResult.success(hostID: UUID(), latency: .milliseconds(5))
        await boundary.setFailures([
            sample.id: [CKError(.networkFailure, userInfo: [CKErrorRetryAfterKey: 1.0])]
        ])

        await service.setEnabled(true, hosts: [])
        try await history.appendAndWait([sample])
        _ = await service.uploadSamples([sample])
        try await sleeper.waitForSleepStart()
        await service.setEnabled(false, hosts: [])

        let batches = await boundary.sampleBatches()
        let unsyncedIDs = await history.unsyncedIDs()
        XCTAssertEqual(batches, [[sample.id]])
        XCTAssertEqual(unsyncedIDs, [sample.id])
        XCTAssertEqual(sleeper.pendingDelays(), [])
    }

    func testRedundantEnableReconcilesChangedHostsBeforeDrainingSamples() async throws {
        let original = HostConfig(displayName: "Original", address: "old.example")
        let changed = HostConfig(
            id: original.id,
            displayName: "Changed",
            address: "new.example",
            method: original.method,
            port: original.port,
            interval: original.interval,
            timeout: original.timeout,
            thresholds: original.thresholds,
            isEnabled: original.isEnabled
        )
        let history = DrainHardeningOutbox()
        let boundary = DrainHardeningBoundary()
        let service = makeService(history: history, boundary: boundary, hosts: [original])

        await service.setEnabled(true, hosts: [original])
        try await waitForDrain { await boundary.hostConfigs().count == 1 }
        await service.setEnabled(true, hosts: [changed])
        try await waitForDrain { await boundary.hostConfigs().count == 2 }

        let reconciledHosts = await boundary.hostConfigs()
        XCTAssertEqual(reconciledHosts.last, changed)
        await service.setEnabled(true, hosts: [changed])
        let hostUploadCount = await boundary.hostConfigs().count
        XCTAssertEqual(hostUploadCount, 2)
        await service.setEnabled(false, hosts: [])
    }

    func testInitialUnavailableAccountRecoveryAutomaticallyDrainsBacklog() async throws {
        let history = DrainHardeningOutbox()
        let boundary = RecoveryDrainBoundary(availability: .unavailable)
        let host = HostConfig(displayName: "Recovery host", address: "recovery.example")
        let service = makeRecoveryService(history: history, boundary: boundary, hosts: [host])
        let sample = PingResult.success(hostID: host.id, latency: .milliseconds(6))
        try await history.appendAndWait([sample])

        await service.setEnabled(true, hosts: [host])
        let initialUnsyncedIDs = await history.unsyncedIDs()
        XCTAssertEqual(initialUnsyncedIDs, [sample.id])

        await boundary.setAvailability(.privateAccount)
        await boundary.emitAccountChange()
        try await waitForDrain { await history.unsyncedIDs().isEmpty }

        let batches = await boundary.sampleBatches()
        let hostConfigs = await boundary.hostConfigs()
        XCTAssertEqual(batches, [[sample.id]])
        XCTAssertEqual(hostConfigs, [host])
        await service.setEnabled(false, hosts: [])
    }

    func testActiveAccountRecoveryAutomaticallyDrainsBacklogQueuedWhileUnavailable() async throws {
        let history = DrainHardeningOutbox()
        let boundary = RecoveryDrainBoundary(availability: .privateAccount)
        let service = makeRecoveryService(history: history, boundary: boundary)
        let sample = PingResult.success(hostID: UUID(), latency: .milliseconds(6))

        await service.setEnabled(true, hosts: [])
        await boundary.setAvailability(.unavailable)
        await boundary.emitAccountChange()
        try await waitForDrain { await service.status() == .accountUnavailable }
        try await history.appendAndWait([sample])

        await boundary.setAvailability(.privateAccount)
        await boundary.emitAccountChange()
        try await waitForDrain { await history.unsyncedIDs().isEmpty }

        let batches = await boundary.sampleBatches()
        XCTAssertEqual(batches, [[sample.id]])
        await service.setEnabled(false, hosts: [])
    }

    func testAccountSwitchClearsOldLocalAcknowledgementAndReuploadsToNewAccount() async throws {
        let history = DrainHardeningOutbox()
        let boundary = RecoveryDrainBoundary(availability: .privateAccount)
        let service = makeRecoveryService(history: history, boundary: boundary)
        let sample = PingResult.success(hostID: UUID(), latency: .milliseconds(6))
        await history.failNextMarkAttempts(3)

        await service.setEnabled(true, hosts: [])
        try await history.appendAndWait([sample])
        await service.samplesDidBecomeDurable()
        try await waitForDrain { await history.markAttemptCount() == 3 }
        let oldAccountBatches = await boundary.sampleBatches()
        let unsyncedBeforeSwitch = await history.unsyncedIDs()
        XCTAssertEqual(oldAccountBatches, [[sample.id]])
        XCTAssertEqual(unsyncedBeforeSwitch, [sample.id])

        await boundary.emitAccountChange()
        try await waitForDrain { await history.unsyncedIDs().isEmpty }

        let allAccountBatches = await boundary.sampleBatches()
        XCTAssertEqual(allAccountBatches, [[sample.id], [sample.id]])
        await service.setEnabled(false, hosts: [])
    }

    func testDeleteSamplesReportsFailedMarkAndCanRetryAfterRepair() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("History.sqlite")
        let history = SQLiteHistoryStore(url: url)
        let boundary = DrainHardeningBoundary()
        let service = makeService(history: history, boundary: boundary)
        await service.setEnabled(true, hosts: [])
        await service.drainPendingSampleDeletions()
        let id = UUID()
        try executeDrainHistorySQL("ALTER TABLE pending_sample_deletions RENAME TO hidden_deletions;", at: url)
        do {
            try await service.deleteSamples(ids: [id])
            XCTFail("failed persistence must reach the caller before any upload")
        } catch {}
        let beforeRepair = await boundary.deletionBatches()
        XCTAssertTrue(beforeRepair.isEmpty)
        try executeDrainHistorySQL("ALTER TABLE hidden_deletions RENAME TO pending_sample_deletions;", at: url)
        try await service.deleteSamples(ids: [id])
        let afterRepair = await boundary.deletionBatches()
        XCTAssertEqual(afterRepair, [[id]])
        await service.setEnabled(false, hosts: [])
    }

    func testDeleteSamplesPropagatesDeletionsToCloudKit() async throws {
        let history = DrainHardeningOutbox()
        let boundary = DrainHardeningBoundary()
        let service = makeService(history: history, boundary: boundary)
        let deletedIDs = [UUID(), UUID()]

        await service.setEnabled(true, hosts: [])
        try await service.deleteSamples(ids: deletedIDs)

        let batches = await boundary.deletionBatches()
        XCTAssertEqual(batches.map(Set.init), [Set(deletedIDs)])
        await service.setEnabled(false, hosts: [])
    }

    func testSampleDeletionBacklogSurvivesServiceRestartAndDrainsEveryID() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("History.sqlite")
        let suite = "CloudSyncDeletionRestart.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let firstBoundary = DrainHardeningBoundary()
        await firstBoundary.setAvailability(.unavailable)
        let firstStore = SQLiteHistoryStore(url: url)
        let first = PingScopeCloudSyncService(
            historyStore: firstStore, hostStore: DrainHardeningHostStore(hosts: []),
            boundary: firstBoundary, recordBuilder: DefaultCloudSyncRecordBuilder(), registrySuiteName: suite
        )
        registerCleanup(for: first)
        await first.setEnabled(true, hosts: [])
        let ids = (0..<10_001).map { _ in UUID() }
        try await first.markSampleDeletions(ids)
        let persisted = try await firstStore.pendingSampleDeletions()
        XCTAssertEqual(persisted.count, 10_001)
        await first.setEnabled(false, hosts: [])

        let nextBoundary = DrainHardeningBoundary()
        let nextStore = SQLiteHistoryStore(url: url)
        let next = PingScopeCloudSyncService(
            historyStore: nextStore, hostStore: DrainHardeningHostStore(hosts: []),
            boundary: nextBoundary, recordBuilder: DefaultCloudSyncRecordBuilder(), registrySuiteName: suite
        )
        registerCleanup(for: next)
        await next.setEnabled(true, hosts: [])
        try await waitForDrain(timeout: .seconds(10)) {
            await nextBoundary.deletionBatches().last?.count == 1
        }
        try await waitForDrain { (try? await nextStore.pendingSampleDeletions().isEmpty) == true }
        let batches = await nextBoundary.deletionBatches()
        XCTAssertTrue(Set(batches.flatMap { $0 }) == Set(ids), "all 10,001 deletions must reach the boundary")
        XCTAssertTrue(batches.allSatisfy { $0.count <= 200 })
        await next.setEnabled(false, hosts: [])
    }

    func testDeleteSamplesWhileDisabledDoesNotQueueCloudTombstones() async throws {
        let history = DrainHardeningOutbox()
        let boundary = DrainHardeningBoundary()
        let service = makeService(history: history, boundary: boundary)
        let deletedID = UUID()

        // Sync off: local deletion is local and must not create a CloudKit
        // tombstone or rewrite the defaults queue.
        try await service.deleteSamples(ids: [deletedID])
        let tombstonesBeforeEnable = try await history.pendingSampleDeletions()
        let batchesBeforeEnable = await boundary.deletionBatches()
        XCTAssertTrue(tombstonesBeforeEnable.isEmpty)
        XCTAssertEqual(batchesBeforeEnable, [])

        await service.setEnabled(true, hosts: [])
        await service.drainPendingSampleDeletions()
        let batchesAfterEnable = await boundary.deletionBatches()
        XCTAssertEqual(batchesAfterEnable, [])
        await service.setEnabled(false, hosts: [])
    }

    private enum PendingDeletionTrigger: Sendable {
        case activation
        case accountRecovery
        case explicitUpload
    }

    private func assertPendingDeletionsStartBeforeNextSamplePage(
        trigger: PendingDeletionTrigger,
        filteringFirstSnapshot: Bool = false
    ) async throws {
        let history = DrainHardeningOutbox()
        let boundary = DrainHardeningBoundary()
        let host = HostConfig(displayName: "Backlog host", address: "backlog.example")
        let service = makeService(history: history, boundary: boundary, hosts: [host])
        switch trigger {
        case .activation:
            break
        case .accountRecovery:
            await boundary.setAvailability(.unavailable)
            await service.setEnabled(true, hosts: [host])
            await boundary.setAvailability(.privateAccount)
        case .explicitUpload:
            await service.setEnabled(true, hosts: [host])
            await service.drainPendingSampleDeletions()
        }
        let deletedID = UUID()
        await history.markPendingSampleDeletions([deletedID])
        let first = PingResult.success(hostID: host.id, latency: .milliseconds(1))
        let replacement = PingResult.success(hostID: host.id, latency: .milliseconds(2))
        try await history.appendAndWait([first])
        let readGate = ManualCloudSleeper()
        defer { readGate.cancelAll() }
        if filteringFirstSnapshot {
            await history.setNextUnsyncedReadHook {
                try? await history.deleteSamples(ids: [first.id])
                await history.append(replacement)
                // The next read validates the earlier snapshot. Arm the gate
                // there so only the following drain-page read is suspended.
                await history.setNextUnsyncedReadHook {
                    await history.setNextUnsyncedReadHook {
                        try? await readGate.sleep(for: .seconds(1))
                    }
                }
            }
        } else {
            await boundary.setNextSampleUploadHook {
                await history.append(replacement)
                // The coordinator has already validated this upload. The
                // next read is outside its serialized upload queue.
                await history.setNextUnsyncedReadHook {
                    try? await readGate.sleep(for: .seconds(1))
                }
            }
        }

        let finished = XCTestExpectation(description: "Sample backlog operation finishes")
        let operation = Task {
            defer { finished.fulfill() }
            switch trigger {
            case .activation:
                await service.setEnabled(true, hosts: [host])
                return true
            case .accountRecovery:
                await boundary.emitAccountChange()
                return true
            case .explicitUpload:
                return await service.uploadSamples([])
            }
        }
        registerCleanup(for: operation, service: service, gate: readGate)
        try await readGate.waitForSleepStart()
        do {
            try await waitForDrain { (try? await history.pendingSampleDeletions().isEmpty) == true }
        } catch DrainHardeningWaitError.timedOut {
            // Leave the next page held while asserting the missing attempt.
        }
        let deletions = await boundary.deletionBatches()
        let pendingDeletions = try await history.pendingSampleDeletions()
        let acknowledged = await history.acknowledgedIDs()
        let pendingSamples = await history.unsyncedIDs()
        let sampleBatches = await boundary.sampleBatches()
        XCTAssertEqual(deletions, [[deletedID]], "pending deletions must start before the sample backlog empties")
        XCTAssertTrue(pendingDeletions.isEmpty, "deletion confirmation must not depend on the held sample read")
        XCTAssertEqual(acknowledged, filteringFirstSnapshot ? [] : [first.id])
        XCTAssertEqual(pendingSamples, [replacement.id])
        XCTAssertEqual(sampleBatches, filteringFirstSnapshot ? [] : [[first.id]])

        readGate.cancelAll()
        try await waitForCloudCompletion([finished])
        let drained = await operation.value
        XCTAssertTrue(drained)
        let finalAcknowledged = await history.acknowledgedIDs()
        XCTAssertEqual(finalAcknowledged, filteringFirstSnapshot ? [replacement.id] : [first.id, replacement.id])
        let remainingSamples = await history.unsyncedIDs()
        XCTAssertTrue(remainingSamples.isEmpty, "scheduling deletions must preserve sample backlog progress")
    }

    private func assertStartupFinishesBeforeSampleDeletion(recoveringAccount: Bool) async throws {
        let history = DrainHardeningOutbox()
        let boundary = DrainHardeningBoundary()
        let host = HostConfig(displayName: "Startup host", address: "startup.example")
        let service = makeService(history: history, boundary: boundary, hosts: [host])
        await boundary.setAvailability(.unavailable)
        await service.setEnabled(true, hosts: [host])
        let deletedID = UUID()
        try await service.markSampleDeletions([deletedID])
        let healthy = PingResult.success(hostID: host.id, latency: .milliseconds(2))
        try await history.appendAndWait([healthy])
        let deletionGate = ManualCloudSleeper()
        defer { deletionGate.cancelAll() }
        await boundary.setNextDeletionUploadHook { try? await deletionGate.sleep(for: .seconds(1)) }
        await boundary.setAvailability(.privateAccount)
        let completed = AsyncFirstResult<Bool>()
        let finished = expectation(description: "Cloud startup finishes")
        let startup = Task {
            if recoveringAccount {
                await boundary.emitAccountChange()
            } else {
                await service.setEnabled(true, hosts: [host])
            }
            await completed.finish(true)
            finished.fulfill()
        }
        defer { startup.cancel() }
        try await deletionGate.waitForSleepStart()
        let finishedBeforeDeletion = await withTaskGroup(of: Bool.self) { group in
            group.addTask { (try? await completed.value()) ?? false }
            group.addTask { try? await Task.sleep(for: .milliseconds(200)); return false }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
        let uploadedHosts = await boundary.hostConfigs()
        let acknowledged = await history.acknowledgedIDs()
        XCTAssertTrue(finishedBeforeDeletion, "startup must not wait behind a deletion backlog")
        XCTAssertEqual(uploadedHosts, [host])
        XCTAssertEqual(acknowledged, [healthy.id])
        XCTAssertTrue(deletionGate.releaseNext())
        try await waitForCloudCompletion([finished])
        await service.drainPendingSampleDeletions()
        await service.setEnabled(false, hosts: [])
    }

    private func makeService(
        history: any PingHistoryStore,
        boundary: DrainHardeningBoundary,
        hosts: [HostConfig] = [],
        hostStore: (any SharedHostStoring)? = nil,
        sleep: @escaping @Sendable (Duration) async throws -> Void = {
            try await Task.sleep(for: $0)
        }
    ) -> PingScopeCloudSyncService {
        let service = PingScopeCloudSyncService(
            historyStore: history,
            hostStore: hostStore ?? DrainHardeningHostStore(hosts: hosts),
            boundary: boundary,
            recordBuilder: DefaultCloudSyncRecordBuilder(),
            registrySuiteName: "CloudSyncDrainHardening-\(UUID().uuidString)",
            sleep: sleep
        )
        registerCleanup(for: service)
        return service
    }

    private func append(
        _ samples: [PingResult],
        to history: DrainHardeningOutbox,
        service: PingScopeCloudSyncService
    ) async throws {
        try await history.appendAndWait(samples)
        await service.samplesDidBecomeDurable()
    }

    private func makeRecoveryService(
        history: DrainHardeningOutbox,
        boundary: RecoveryDrainBoundary,
        hosts: [HostConfig] = []
    ) -> PingScopeCloudSyncService {
        let service = PingScopeCloudSyncService(
            historyStore: history,
            hostStore: DrainHardeningHostStore(hosts: hosts),
            boundary: boundary,
            recordBuilder: DefaultCloudSyncRecordBuilder(),
            registrySuiteName: "CloudSyncRecoveryDrainHardening-\(UUID().uuidString)"
        )
        registerCleanup(for: service)
        return service
    }

    private func registerCleanup(for service: PingScopeCloudSyncService) {
        addTeardownBlock {
            let stopped = XCTestExpectation(description: "Cloud test service stops")
            let cleanup = Task {
                await service.setEnabled(false, hosts: [])
                stopped.fulfill()
            }
            defer { cleanup.cancel() }
            try await waitForCloudCompletion([stopped])
        }
    }

    private func registerCleanup(
        for operation: Task<Bool, Never>,
        service: PingScopeCloudSyncService,
        gate: ManualCloudSleeper? = nil
    ) {
        addTeardownBlock {
            gate?.cancelAll()
            operation.cancel()
            let stopped = XCTestExpectation(description: "Sample backlog operation stops")
            let cleanup = Task {
                await service.setEnabled(false, hosts: [])
                _ = await operation.value
                stopped.fulfill()
            }
            defer { cleanup.cancel() }
            try await waitForCloudCompletion([stopped])
        }
    }
}

private actor HostDeletionCleanupHistoryStore: PingHistoryStore, CloudSyncHistoryMetadataStoring {
    let cleanupGate: ManualCloudSleeper?
    private let receiptGate: ManualCloudSleeper?
    private var hasGatedReceipt = false
    private var hasGatedCleanup = false
    private var sampleDeletions: Set<UUID> = []

    init(cleanupGate: ManualCloudSleeper? = nil, receiptGate: ManualCloudSleeper? = nil) {
        self.cleanupGate = cleanupGate
        self.receiptGate = receiptGate
    }
    func append(_ result: PingResult) async {}
    func samples(hostID: UUID, since: Date, limit: Int) async -> [PingResult] { [] }
    func latestSamples(hostID: UUID, since: Date, limit: Int) async -> [PingResult] { [] }
    func prune(olderThan cutoff: Date) async {}
    func deleteAll() async {}
    func pendingSampleDeletions() async throws -> Set<UUID> { sampleDeletions }
    func markPendingSampleDeletions(_ ids: [UUID]) async { sampleDeletions.formUnion(ids) }
    func confirmSampleDeletions(_ ids: [UUID]) async throws { sampleDeletions.subtract(ids) }
    func pendingSampleDeletionBatch(limit: Int) async throws -> [UUID] {
        try await pendingSampleDeletionBatch(limit: limit, after: nil)
    }
    func pendingSampleDeletionBatch(limit: Int, after id: UUID?) async throws -> [UUID] {
        Array(sampleDeletions.filter { candidate in id.map { candidate.uuidString > $0.uuidString } ?? true }
            .sorted { $0.uuidString < $1.uuidString }.prefix(limit))
    }
    func pendingSampleDeletions(matching ids: [UUID]) async throws -> Set<UUID> { sampleDeletions.intersection(ids) }
    func deleteSamplesAndMarkPendingDeletions(ids: [UUID]) async throws { sampleDeletions.formUnion(ids) }
    func rejectedHostVersionReceipt(hostID: UUID, wireModifiedAt: Date, receivedAtIfNew: Date?) async throws -> Date? {
        if !hasGatedReceipt, let receiptGate {
            hasGatedReceipt = true
            try await receiptGate.sleep(for: .seconds(1))
        }
        return nil
    }
    func removeRejectedHostVersions(hostID: UUID) async throws {
        guard !hasGatedCleanup, let cleanupGate else { return }
        hasGatedCleanup = true
        try await cleanupGate.sleep(for: .seconds(1))
    }
}

private actor DrainHardeningOutbox: PingHistoryStore, PendingSampleDeletionStoring {
    private var readFailures = 0
    private var validationFailures = 0
    func failNextReads(_ count: Int, duringValidation: Bool) {
        if duringValidation { validationFailures = count } else { readFailures = count }
    }
    func unsyncedSampleIDs(matching ids: [UUID]) async throws -> Set<UUID> {
        if validationFailures > 0 {
            validationFailures -= 1
            throw CocoaError(.fileReadUnknown)
        }
        let live = try await unsyncedSamples(limit: Int.max)
        return Set(live.map(\.id)).intersection(ids)
    }
    private var values: [UUID: PingResult] = [:]
    private var order: [UUID] = []
    private var acknowledged: [UUID] = []
    private var remainingMarkFailures = 0
    private var markAttempts = 0
    private var nextUnsyncedReadHook: (@Sendable () async -> Void)?
    private var insertionOrder: [UUID] = []
    private var deletionIDs: Set<UUID> = []
    private var remainingDeletionConfirmationFailures = 0
    private var fallbackPrunes = 0

    func pendingSampleDeletions() async throws -> Set<UUID> { deletionIDs }
    func markPendingSampleDeletions(_ ids: [UUID]) async { deletionIDs.formUnion(ids) }
    func confirmSampleDeletions(_ ids: [UUID]) async throws {
        if remainingDeletionConfirmationFailures > 0 {
            remainingDeletionConfirmationFailures -= 1
            throw DrainHardeningOutboxError.forcedMarkFailure
        }
        deletionIDs.subtract(ids)
    }
    func failNextDeletionConfirmations(_ count: Int) { remainingDeletionConfirmationFailures = count }

    func append(_ result: PingResult) async { appendLocally([result]) }
    func append(_ results: [PingResult]) async { appendLocally(results) }
    func appendAndWait(_ results: [PingResult]) async throws { appendLocally(results) }
    func unsyncedSamples(limit: Int) async throws -> [PingResult] {
        let snapshot = order.prefix(limit).compactMap { values[$0] }
        let hook = nextUnsyncedReadHook
        nextUnsyncedReadHook = nil
        await hook?()
        return snapshot
    }
    func unsyncedSamples(limit: Int, after cursor: PingHistoryOutboxCursor?) async throws -> [PingResult] {
        if readFailures > 0 {
            readFailures -= 1
            throw CocoaError(.fileReadUnknown)
        }
        guard let cursor, let index = insertionOrder.firstIndex(of: cursor.id) else {
            return try await unsyncedSamples(limit: limit)
        }
        let laterIDs = Set(insertionOrder.dropFirst(index + 1))
        return Array(order.lazy.filter { laterIDs.contains($0) }.prefix(limit).compactMap { self.values[$0] })
    }
    func deleteSamples(ids: [UUID]) async throws {
        let ids = Set(ids)
        order.removeAll { ids.contains($0) }
        for id in ids { values[id] = nil }
    }
    func markSamplesSynced(ids: [UUID]) async throws {
        markAttempts += 1
        if remainingMarkFailures > 0 {
            remainingMarkFailures -= 1
            throw DrainHardeningOutboxError.forcedMarkFailure
        }
        acknowledged.append(contentsOf: ids)
        let ids = Set(ids)
        order.removeAll { ids.contains($0) }
    }
    func samples(hostID: UUID, since: Date, limit: Int) async -> [PingResult] { [] }
    func latestSamples(hostID: UUID, since: Date, limit: Int) async -> [PingResult] { [] }
    func prune(olderThan cutoff: Date) async { fallbackPrunes += 1 }
    func deleteAll() async {}

    func unsyncedIDs() -> [UUID] { order }
    func acknowledgedIDs() -> [UUID] { acknowledged }
    func pruneCount() -> Int { fallbackPrunes }
    func failNextMarkAttempts(_ count: Int) { remainingMarkFailures = count }
    func markAttemptCount() -> Int { markAttempts }
    func setNextUnsyncedReadHook(_ hook: @escaping @Sendable () async -> Void) { nextUnsyncedReadHook = hook }
    func waitForUnsyncedQueueToEmpty(timeout: Duration = .seconds(1)) async throws {
        try await waitForDrain(timeout: timeout) { await self.unsyncedIDs().isEmpty }
    }

    private func appendLocally(_ samples: [PingResult]) {
        for sample in samples where values.updateValue(sample, forKey: sample.id) == nil {
            order.append(sample.id)
            insertionOrder.append(sample.id)
        }
    }
}

private enum DrainHardeningOutboxError: Error {
    case forcedMarkFailure
}

private actor DrainHardeningBoundary: CloudSyncEngineBoundary {
    private var nextSampleUploadHook: (@Sendable () async -> Void)?
    private var nextDeletionUploadHook: (@Sendable () async -> Void)?
    private var failuresBySampleID: [UUID: [CKError]] = [:]
    private var sampleBatchesStorage: [[UUID]] = []
    private var deletionBatchesStorage: [[UUID]] = []
    private var sampleAttemptDatesStorage: [Date] = []
    private var hostConfigsStorage: [HostConfig] = []
    private var shouldFailHostUpload = false
    func failNextHostUpload() { shouldFailHostUpload = true }
    private var hostRecordsStorage: [MonitoredHostRecord] = []
    private var remainingWholeUploadFailures = 0
    private var wholeUploadError: Error = DrainHardeningBoundaryError.forced
    private var unknownSampleIDs: Set<UUID> = []
    private var unconfirmedDeletionIDs: Set<UUID> = []
    private var deletionFailures: [CKRecord.ID: CKError] = [:]
    private var availability: CloudSyncAccountAvailability = .privateAccount
    private var accountChangeHandler: (@concurrent @Sendable () async -> Void)?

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
        if !deletions.isEmpty {
            deletionBatchesStorage.append(deletions.compactMap { UUID(uuidString: $0.recordName) })
            let hook = nextDeletionUploadHook
            nextDeletionUploadHook = nil
            await hook?()
        }
        let sampleRecords = records.filter { $0.recordType == PingScopeCloudKitModel.RecordType.pingSample }
        let sampleIDs = sampleRecords.compactMap { UUID(uuidString: $0.recordID.recordName) }
        if !sampleIDs.isEmpty {
            sampleBatchesStorage.append(sampleIDs)
            sampleAttemptDatesStorage.append(Date())
            let hook = nextSampleUploadHook
            nextSampleUploadHook = nil
            await hook?()
        }
        if remainingWholeUploadFailures > 0 {
            remainingWholeUploadFailures -= 1
            throw wholeUploadError
        }
        for record in records where record.recordType == PingScopeCloudKitModel.RecordType.monitoredHost {
            if shouldFailHostUpload {
                shouldFailHostUpload = false
                throw DrainHardeningBoundaryError.forced
            }
            if let host = MonitoredHostRecordMapper.monitoredHost(from: record) {
                hostConfigsStorage.append(host.config)
                hostRecordsStorage.append(host)
            }
        }

        let requested = Set(records.map(\.recordID) + deletions)
        var failures: [CKRecord.ID: CKError] = [:]
        for record in sampleRecords {
            guard let id = UUID(uuidString: record.recordID.recordName),
                  var scriptedErrors = failuresBySampleID[id],
                  !scriptedErrors.isEmpty else { continue }
            failures[record.recordID] = scriptedErrors.removeFirst()
            failuresBySampleID[id] = scriptedErrors
        }
        return CloudSyncUploadConfirmation(
            requestedRecordIDs: requested,
            confirmedRecordIDs: requested
                .subtracting(Set(deletions.filter {
                    UUID(uuidString: $0.recordName).map(unconfirmedDeletionIDs.contains) ?? false
                }))
                .subtracting(Set(failures.keys))
                .subtracting(Set(deletionFailures.keys))
                .subtracting(Set(sampleRecords.filter {
                    UUID(uuidString: $0.recordID.recordName).map(unknownSampleIDs.contains) ?? false
                }.map(\.recordID))),
            failedRecordSaveErrors: failures,
            failedRecordDeleteErrors: deletionFailures
        )
    }

    func setFailures(_ values: [UUID: [CKError]]) { failuresBySampleID = values }
    func setNextSampleUploadHook(_ hook: @escaping @Sendable () async -> Void) { nextSampleUploadHook = hook }
    func setNextDeletionUploadHook(_ hook: @escaping @Sendable () async -> Void) { nextDeletionUploadHook = hook }
    func setUnknownSampleIDs(_ ids: Set<UUID>) { unknownSampleIDs = ids }
    func setUnconfirmedDeletionIDs(_ ids: Set<UUID>) { unconfirmedDeletionIDs = ids }
    func setDeletionFailures(_ failures: [CKRecord.ID: CKError]) { deletionFailures = failures }
    func failWholeUploads(count: Int, error: Error = DrainHardeningBoundaryError.forced) {
        remainingWholeUploadFailures = count
        wholeUploadError = error
    }
    func setAvailability(_ availability: CloudSyncAccountAvailability) { self.availability = availability }
    func emitAccountChange() async {
        let handler = accountChangeHandler
        await handler?()
    }
    func sampleBatches() -> [[UUID]] { sampleBatchesStorage }
    func deletionBatches() -> [[UUID]] { deletionBatchesStorage }
    func waitForSampleBatchCount(_ count: Int, timeout: Duration = .seconds(1)) async throws {
        try await waitForDrain(timeout: timeout) { await self.sampleBatches().count >= count }
    }
    func sampleAttemptDates() -> [Date] { sampleAttemptDatesStorage }
    func hostConfigs() -> [HostConfig] { hostConfigsStorage }
    func hostRecords() -> [MonitoredHostRecord] { hostRecordsStorage }
}

private enum DrainHardeningBoundaryError: Error {
    case forced
}

private actor RecordingCloudSleeper {
    private var recordedDelays: [Duration] = []

    func sleep(for duration: Duration) async throws {
        recordedDelays.append(duration)
    }

    func delays() -> [Duration] { recordedDelays }

    func waitForDelayCount(_ count: Int, timeout: Duration = .seconds(1)) async throws {
        try await waitForDrain(timeout: timeout) { await self.delays().count >= count }
    }
}

private final class GatedBackoffRecordingSleeper: @unchecked Sendable {
    private let lock = NSLock()
    private var pending: [UUID: CheckedContinuation<Void, Error>] = [:]
    private var recordedDelays: [Duration] = []
    private var isClosed = false

    func sleep(for duration: Duration) async throws {
        guard !lock.withLock({ isClosed }) else { throw CancellationError() }
        guard duration >= .seconds(1) else { return }
        let id = UUID()
        try await withTaskCancellationHandler(operation: {
            try Task.checkCancellation()
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                lock.lock()
                if Task.isCancelled || isClosed {
                    lock.unlock()
                    continuation.resume(throwing: CancellationError())
                    return
                }
                recordedDelays.append(duration)
                pending[id] = continuation
                lock.unlock()
            }
        }, onCancel: {
            self.cancel(id: id)
        })
    }

    func waitForBackoffCount(_ count: Int, timeout: Duration = .seconds(1)) async throws {
        try await waitForDrain(timeout: timeout) { self.backoffDelays().count >= count }
    }

    func backoffDelays() -> [Duration] {
        lock.lock()
        defer { lock.unlock() }
        return recordedDelays
    }

    func pendingBackoffCount() -> Int {
        lock.withLock { pending.count }
    }

    func releaseNext() -> Bool {
        let continuation = lock.withLock {
            pending.keys.first.flatMap { pending.removeValue(forKey: $0) }
        }
        continuation?.resume()
        return continuation != nil
    }

    func cancelAll() {
        let continuations = lock.withLock {
            isClosed = true
            let continuations = Array(pending.values)
            pending.removeAll()
            return continuations
        }
        continuations.forEach { $0.resume(throwing: CancellationError()) }
    }

    private func cancel(id: UUID) {
        lock.lock()
        let continuation = pending.removeValue(forKey: id)
        lock.unlock()
        continuation?.resume(throwing: CancellationError())
    }
}

private final class ManualCloudSleeper: @unchecked Sendable {
    private let lock = NSLock()
    private var pending: [UUID: (continuation: CheckedContinuation<Void, Error>, delay: Duration)] = [:]
    private var isClosed = false

    func sleep(for duration: Duration) async throws {
        let id = UUID()
        try await withTaskCancellationHandler(operation: {
            try Task.checkCancellation()
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                lock.lock()
                if Task.isCancelled || isClosed {
                    lock.unlock()
                    continuation.resume(throwing: CancellationError())
                    return
                }
                pending[id] = (continuation, duration)
                lock.unlock()
            }
        }, onCancel: {
            self.cancel(id: id)
        })
    }

    func waitForSleepStart(timeout: Duration = .seconds(1)) async throws {
        try await waitForDrain(timeout: timeout) { !self.pendingDelays().isEmpty }
    }

    func pendingDelays() -> [Duration] {
        lock.lock()
        defer { lock.unlock() }
        return pending.values.map(\.delay)
    }

    func releaseNext() -> Bool {
        lock.lock()
        guard let id = pending.keys.first,
              let continuation = pending.removeValue(forKey: id)?.continuation else {
            lock.unlock()
            return false
        }
        lock.unlock()
        continuation.resume()
        return true
    }

    func cancelAll() {
        let continuations = lock.withLock {
            isClosed = true
            let continuations = pending.values.map(\.continuation)
            pending.removeAll()
            return continuations
        }
        continuations.forEach { $0.resume(throwing: CancellationError()) }
    }

    private func cancel(id: UUID) {
        lock.lock()
        let continuation = pending.removeValue(forKey: id)?.continuation
        lock.unlock()
        continuation?.resume(throwing: CancellationError())
    }
}

private actor SuspendedRetryBoundary: CloudSyncEngineBoundary {
    private var batches: [[UUID]] = []
    private var firstUploadContinuation: CheckedContinuation<Void, Never>?
    private var isStopped = false

    func accountAvailability() async -> CloudSyncAccountAvailability { .privateAccount }
    func start() async throws { isStopped = false }
    func stop() async {
        isStopped = true
        releaseFirstUpload()
    }

    func upload(
        records: [CKRecord],
        deletions: [CKRecord.ID]
    ) async throws -> CloudSyncUploadConfirmation {
        guard !isStopped else { throw CancellationError() }
        _ = deletions
        let ids = records
            .filter { $0.recordType == PingScopeCloudKitModel.RecordType.pingSample }
            .compactMap { UUID(uuidString: $0.recordID.recordName) }
        guard !ids.isEmpty else {
            return CloudSyncUploadConfirmation(confirming: records, deletions: deletions)
        }
        batches.append(ids)
        if batches.count == 1 {
            await withCheckedContinuation { continuation in
                firstUploadContinuation = continuation
            }
            throw CKError(.networkFailure, userInfo: [CKErrorRetryAfterKey: 5.0])
        }
        return CloudSyncUploadConfirmation(confirming: records, deletions: deletions)
    }

    func waitForFirstUpload(timeout: Duration = .seconds(1)) async throws {
        try await waitForDrain(timeout: timeout) { await self.sampleBatches().count >= 1 }
    }

    func releaseFirstUpload() {
        let continuation = firstUploadContinuation
        firstUploadContinuation = nil
        continuation?.resume()
    }

    func sampleBatches() -> [[UUID]] { batches }
}

private actor RecoveryDrainBoundary: CloudSyncEngineBoundary {
    private var availability: CloudSyncAccountAvailability
    private var accountChangeHandler: (@concurrent @Sendable () async -> Void)?
    private var batches: [[UUID]] = []
    private var uploadedHosts: [HostConfig] = []

    init(availability: CloudSyncAccountAvailability) {
        self.availability = availability
    }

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
        let ids = records
            .filter { $0.recordType == PingScopeCloudKitModel.RecordType.pingSample }
            .compactMap { UUID(uuidString: $0.recordID.recordName) }
        if !ids.isEmpty { batches.append(ids) }
        for record in records where record.recordType == PingScopeCloudKitModel.RecordType.monitoredHost {
            if let host = MonitoredHostRecordMapper.monitoredHost(from: record)?.config {
                uploadedHosts.append(host)
            }
        }
        return CloudSyncUploadConfirmation(confirming: records, deletions: deletions)
    }

    func setAvailability(_ availability: CloudSyncAccountAvailability) {
        self.availability = availability
    }

    func emitAccountChange() async {
        let handler = accountChangeHandler
        await handler?()
    }

    func sampleBatches() -> [[UUID]] { batches }
    func hostConfigs() -> [HostConfig] { uploadedHosts }
}

private final class MutableDrainHostStore: CloudSyncFixtureHostStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var state: SharedHostStoreState
    private let failsSave: Bool

    init(hosts: [HostConfig], failsSave: Bool = false) {
        state = SharedHostStoreState(hosts: hosts)
        self.failsSave = failsSave
    }

    func load() -> SharedHostStoreLoadResult {
        lock.withLock { SharedHostStoreLoadResult(state: state, source: .shared) }
    }

    func save(_ state: SharedHostStoreState) throws {
        try lock.withLock {
            if failsSave { throw DrainHardeningBoundaryError.forced }
            self.state = state
        }
    }
}

private final class DrainHardeningHostStore: CloudSyncFixtureHostStoring, @unchecked Sendable {
    private let hosts: [HostConfig]

    init(hosts: [HostConfig]) { self.hosts = hosts }

    func load() -> SharedHostStoreLoadResult {
        SharedHostStoreLoadResult(state: SharedHostStoreState(hosts: hosts), source: .shared)
    }

    func save(_ state: SharedHostStoreState) throws { _ = state }
}

private func waitForDrain(
    timeout: Duration = .seconds(1),
    condition: @escaping @Sendable () async -> Bool
) async throws {
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: timeout)
    while !(await condition()) {
        guard clock.now < deadline else {
            throw DrainHardeningWaitError.timedOut
        }
        try await Task.sleep(for: .milliseconds(5))
    }
}

private func waitForCloudCompletion(_ expectations: [XCTestExpectation]) async throws {
    guard await XCTWaiter.fulfillment(of: expectations, timeout: 1) == .completed else {
        throw DrainHardeningWaitError.timedOut
    }
}

private enum DrainHardeningWaitError: Error {
    case timedOut
}

private final class PruneEnumerationRecovery: @unchecked Sendable {
    private let lock = NSLock()
    private let url: URL
    private var failures = 0
    private var error: String?

    init(url: URL) { self.url = url }

    func record(_ message: String) {
        guard message.hasPrefix("history sampleID query failed:") else { return }
        lock.withLock {
            failures += 1
            do {
                try executeDrainHistorySQL("ALTER TABLE hidden_ping_samples RENAME TO ping_samples;", at: url)
            } catch {
                self.error = String(describing: error)
            }
        }
    }

    var failureCount: Int { lock.withLock { failures } }
    var repairError: String? { lock.withLock { error } }
}

private func executeDrainHistorySQL(_ sql: String, at url: URL) throws {
    var database: OpaquePointer?
    let opened = sqlite3_open_v2(url.path, &database, SQLITE_OPEN_READWRITE, nil)
    defer { if let database { sqlite3_close(database) } }
    guard opened == SQLITE_OK, let database else {
        throw DrainHistorySQLError.failed("opening SQLite history: \(opened)")
    }
    guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else {
        throw DrainHistorySQLError.failed(String(cString: sqlite3_errmsg(database)))
    }
}

private enum DrainHistorySQLError: Error {
    case failed(String)
}
