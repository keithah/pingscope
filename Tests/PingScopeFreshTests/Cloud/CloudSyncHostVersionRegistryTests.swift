import PingScopeCore
import XCTest
@testable import PingScopeCloudSync

/// The registry's supersede rules decide whether a local host edit ever
/// reaches iCloud, so they are pinned directly rather than through the
/// service's upload path.
final class CloudSyncHostVersionRegistryTests: XCTestCase {
    func testUnavailableMetadataThrowsInsteadOfClassifyingASaneTimestampAsPoisoned() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let blocker = directory.appendingPathComponent("blocked")
        try Data().write(to: blocker)
        let suite = "CloudSyncMetadataFailure.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let registry = CloudSyncHostVersionRegistry(
            suiteName: suite, metadataStore: SQLiteHistoryStore(url: blocker.appendingPathComponent("History.sqlite"))
        )
        do {
            _ = try await registry.farFutureCutoff(for: UUID(), wireModifiedAt: Date(), receivedAt: Date())
            XCTFail("metadata failure must remain retryable, not become a poisoned-timestamp cutoff")
        } catch {}
    }

    func testFallbackConfirmationRemovesOnlyAcknowledgedLegacyTombstones() async throws {
        let suite = "CloudSyncLegacyFallback.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let ids = [UUID(), UUID()]
        let key = "PingScope.CloudSync.PendingSampleDeletions"
        defaults.set(ids.map(\.uuidString), forKey: key)
        let registry = CloudSyncHostVersionRegistry(suiteName: suite)
        let ready = await registry.preparePersistence(tombstoneStore: registry)
        XCTAssertTrue(ready)
        await registry.confirmSampleDeletions([ids[0]])
        XCTAssertEqual(defaults.stringArray(forKey: key), [ids[1].uuidString])
        let reloaded = CloudSyncHostVersionRegistry(suiteName: suite)
        _ = await reloaded.preparePersistence(tombstoneStore: reloaded)
        let pending = await reloaded.pendingSampleDeletions()
        XCTAssertEqual(pending, [ids[1]])
        await reloaded.confirmSampleDeletions([ids[1]])
        XCTAssertNil(defaults.object(forKey: key))
    }

    func testRemoteDeletionRejectsQueuedHostSaveButAllowsLaterRecreation() async throws {
        try await withRegistry { registry in
            let host = localHost()
            let queued = CloudSyncHostVersion(config: host, modifiedAt: Date().addingTimeInterval(-10))
            await registry.applyBatch([], confirmingDeletions: [host.id])
            let filtered = await registry.filterStillCurrent([queued])
            XCTAssertTrue(filtered.isEmpty)
            await registry.recordIfNotSuperseded([queued])
            let restored = await registry.config(for: host.id)
            XCTAssertNil(restored)
            let recreated = await registry.changedVersions(for: [host], modifiedAt: Date().addingTimeInterval(1))
            XCTAssertEqual(recreated.count, 1)
        }
    }

    func testFarFutureRejectionSurvivesMovedHorizonInterveningVersionsAndRestart() async throws {
        let suiteName = "CloudSyncFutureAnchors.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("History.sqlite")
        let registry = CloudSyncHostVersionRegistry(suiteName: suiteName, metadataStore: SQLiteHistoryStore(url: url))
        let id = UUID()
        let received = Date()
        let wire = received.addingTimeInterval(CloudSyncHostVersionRegistry.maximumClockSkew + 1)
        let firstCutoff = try await registry.farFutureCutoff(for: id, wireModifiedAt: wire, receivedAt: received)
        XCTAssertNotNil(firstCutoff)

        let sane = try await registry.farFutureCutoff(
            for: id, wireModifiedAt: received.addingTimeInterval(0.5), receivedAt: received
        )
        XCTAssertNil(sane)
        _ = try await registry.farFutureCutoff(
            for: id, wireModifiedAt: wire.addingTimeInterval(10), receivedAt: received
        )

        let reloaded = CloudSyncHostVersionRegistry(suiteName: suiteName, metadataStore: SQLiteHistoryStore(url: url))
        let repeated = try await reloaded.farFutureCutoff(
            for: id, wireModifiedAt: wire, receivedAt: received.addingTimeInterval(2)
        )
        XCTAssertEqual(repeated, firstCutoff, "another version must not erase a rejected wire timestamp")
        let laterSane = try await reloaded.farFutureCutoff(
            for: id, wireModifiedAt: wire.addingTimeInterval(100), receivedAt: wire.addingTimeInterval(100)
        )
        XCTAssertNil(laterSane, "new sane versions must remain eligible")
        XCTAssertNil(UserDefaults(suiteName: suiteName)?.object(forKey: "PingScope.CloudSync.FarFutureHostAnchors"))
    }

    func testLegacyRejectedVersionsMigrateBeforeTheHorizonMoves() async throws {
        let suite = "CloudSyncAnchorMigration.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = SQLiteHistoryStore(url: directory.appendingPathComponent("History.sqlite"))
        let id = UUID()
        let received = Date().timeIntervalSince1970
        let wire = received + CloudSyncHostVersionRegistry.maximumClockSkew + 1
        defaults.set([id.uuidString: ["wire": wire, "received": received]], forKey: "PingScope.CloudSync.FarFutureHostAnchors")
        let registry = CloudSyncHostVersionRegistry(suiteName: suite, metadataStore: store)
        let cutoff = try await registry.farFutureCutoff(
            for: id, wireModifiedAt: Date(timeIntervalSince1970: wire),
            receivedAt: Date(timeIntervalSince1970: wire + 100)
        )
        XCTAssertEqual(cutoff, Date(timeIntervalSince1970: received + CloudSyncHostVersionRegistry.maximumClockSkew))
        XCTAssertNil(defaults.object(forKey: "PingScope.CloudSync.FarFutureHostAnchors"))
    }

    private func withRegistry(
        _ body: (CloudSyncHostVersionRegistry) async throws -> Void
    ) async throws {
        let suiteName = "CloudSyncHostVersionRegistryTests.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }
        try await body(CloudSyncHostVersionRegistry(suiteName: suiteName))
    }

    private func localHost(_ name: String = "Local DNS") -> HostConfig {
        HostConfig(id: UUID(), displayName: name, address: "1.1.1.1")
    }

    func testEditQueuedBeforeRemoteAcceptanceIsDropped() async throws {
        try await withRegistry { registry in
            let id = UUID()
            let remote = HostConfig(id: id, displayName: "Remote DNS", address: "1.1.1.1")
            // Peer clock is two minutes ahead: its timestamp sits in our
            // future, which is exactly what used to out-rank later edits.
            await registry.applyBatch(
                [CloudSyncHostVersion(config: remote, modifiedAt: Date().addingTimeInterval(120))],
                confirmingDeletions: []
            )

            let queuedBeforeAcceptance = Date().addingTimeInterval(-10)
            let local = HostConfig(id: id, displayName: "Local DNS", address: "1.1.1.1")
            let versions = await registry.changedVersions(
                for: [local],
                modifiedAt: queuedBeforeAcceptance
            )

            XCTAssertTrue(
                versions.isEmpty,
                "an upload queued before the remote acceptance must not overwrite it"
            )
        }
    }

    func testEditQueuedAfterRemoteAcceptanceStillUploads() async throws {
        try await withRegistry { registry in
            let id = UUID()
            let remote = HostConfig(id: id, displayName: "Remote DNS", address: "1.1.1.1")
            await registry.applyBatch(
                [CloudSyncHostVersion(config: remote, modifiedAt: Date().addingTimeInterval(120))],
                confirmingDeletions: []
            )

            // The user edits after the remote version landed. The remote's
            // modifiedAt is still in our future, so a timestamp comparison
            // would wrongly drop this edit — accept time must decide.
            let queuedAfterAcceptance = Date().addingTimeInterval(5)
            let local = HostConfig(id: id, displayName: "Local DNS", address: "1.1.1.1")
            let versions = await registry.changedVersions(
                for: [local],
                modifiedAt: queuedAfterAcceptance
            )

            XCTAssertEqual(versions.count, 1, "a later local edit must upload")
            let storedRemoteValue = await registry.modifiedAt(for: id)
            let storedRemote = try XCTUnwrap(storedRemoteValue)
            XCTAssertGreaterThan(
                versions[0].modifiedAt,
                storedRemote,
                "the local edit must out-rank the retained peer version on other devices"
            )
        }
    }

    func testRecordIfNotSupersededAppliesTheSameAcceptTimeRule() async throws {
        try await withRegistry { registry in
            let id = UUID()
            let remote = HostConfig(id: id, displayName: "Remote DNS", address: "1.1.1.1")
            let host = HostConfig(id: id, displayName: "Local DNS", address: "1.1.1.1")
            await registry.applyBatch(
                [CloudSyncHostVersion(config: remote, modifiedAt: Date().addingTimeInterval(120))],
                confirmingDeletions: []
            )

            // Queued before acceptance: dropped, registry keeps the remote.
            await registry.recordIfNotSuperseded([
                CloudSyncHostVersion(config: host, modifiedAt: Date().addingTimeInterval(-10))
            ])
            let afterStale = await registry.config(for: host.id)
            XCTAssertEqual(afterStale?.displayName, "Remote DNS")

            // Queued after acceptance: recorded over the remote version.
            await registry.recordIfNotSuperseded([
                CloudSyncHostVersion(config: host, modifiedAt: Date().addingTimeInterval(5))
            ])
            let afterFresh = await registry.config(for: host.id)
            XCTAssertEqual(afterFresh?.displayName, host.displayName)
        }
    }

    func testPoisonedFutureStoredTimestampIsClampedAtLoad() async throws {
        let suiteName = "CloudSyncHostVersionRegistryTests.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }
        let host = localHost()
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let poisoned = Date().addingTimeInterval(60 * 60 * 24 * 365).timeIntervalSince1970
        defaults.set([host.id.uuidString: poisoned], forKey: "PingScope.CloudSync.HostModifiedAt")

        let beforeLoad = Date()
        let registry = CloudSyncHostVersionRegistry(suiteName: suiteName)
        let afterLoad = Date()
        let storedValue = await registry.modifiedAt(for: host.id)
        let stored = try XCTUnwrap(storedValue)

        XCTAssertGreaterThanOrEqual(stored, beforeLoad)
        XCTAssertLessThanOrEqual(stored, afterLoad, "a stored timestamp a year ahead must be repaired to the load time")
        // And the local edit uploads: nothing was accepted this launch, so
        // no accept-time guard can hold it back.
        let versions = await registry.changedVersions(for: [host], modifiedAt: Date())
        XCTAssertEqual(versions.count, 1)
    }

    func testSupportedPeerClockSkewOrderingSurvivesRestart() async throws {
        let suiteName = "CloudSyncHostVersionRegistryTests.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }
        let registry = CloudSyncHostVersionRegistry(suiteName: suiteName)
        let remote = HostConfig(id: UUID(), displayName: "Remote DNS", address: "1.1.1.1")
        let peerTimestamp = Date().addingTimeInterval(3_600)
        await registry.applyBatch(
            [CloudSyncHostVersion(config: remote, modifiedAt: peerTimestamp)],
            confirmingDeletions: []
        )
        let reloaded = CloudSyncHostVersionRegistry(suiteName: suiteName)
        let reloadedOptional = await reloaded.modifiedAt(for: remote.id)
        let reloadedValue = try XCTUnwrap(reloadedOptional)
        XCTAssertEqual(reloadedValue.timeIntervalSince1970, peerTimestamp.timeIntervalSince1970, accuracy: 0.000_001)
    }

    func testFarFutureRemoteTimestampIsRepairedAtAcceptance() async throws {
        try await withRegistry { registry in
            let id = UUID()
            let first = HostConfig(id: id, displayName: "Remote 1", address: "1.1.1.1")
            await registry.applyBatch(
                [CloudSyncHostVersion(config: first, modifiedAt: Date().addingTimeInterval(60 * 60 * 24 * 365))],
                confirmingDeletions: []
            )
            let storedValue = await registry.modifiedAt(for: id)
            let stored = try XCTUnwrap(storedValue)
            XCTAssertLessThanOrEqual(
                stored.timeIntervalSinceNow,
                1,
                "a poisoned timestamp must not create a future ordering block"
            )
        }
    }

    func testRemoteAcceptancePreservesOriginalQueuedUploadTime() async throws {
        try await withRegistry { registry in
            let id = UUID()
            let initial = HostConfig(id: id, displayName: "Initial", address: "1.1.1.1")
            let local = HostConfig(id: id, displayName: "Local", address: "local.example")
            let remote = HostConfig(id: id, displayName: "Remote", address: "remote.example")

            // Establish a stored future version, then clear its queue entry.
            let futureVersion = await registry.changedVersions(
                for: [initial],
                modifiedAt: Date().addingTimeInterval(1_000)
            )
            await registry.recordIfNotSuperseded(futureVersion)

            // Queue this upload before the remote acceptance, but give it an
            // emitted timestamp advanced above the stored future version.
            let stale = await registry.changedVersions(
                for: [local],
                modifiedAt: Date().addingTimeInterval(-10)
            )
            XCTAssertEqual(stale.count, 1)
            XCTAssertGreaterThan(stale[0].modifiedAt, Date().addingTimeInterval(900))

            let remoteModifiedAt = Date().addingTimeInterval(120)
            await registry.applyBatch(
                [CloudSyncHostVersion(config: remote, modifiedAt: remoteModifiedAt)],
                confirmingDeletions: []
            )
            let current = await registry.filterStillCurrent(stale)
            XCTAssertTrue(
                current.isEmpty,
                "the upload keeps its original queue time after the remote accept"
            )
            await registry.recordIfNotSuperseded(stale)
            let acknowledgedConfig = await registry.config(for: id)
            let acknowledgedTimestamp = await registry.modifiedAt(for: id)
            XCTAssertEqual(acknowledgedConfig, remote, "a late acknowledgement must retain the accepted remote edit")
            XCTAssertEqual(acknowledgedTimestamp, remoteModifiedAt)
        }
    }

    func testChangedInitialSnapshotAdvancesPastFutureStoredVersion() async throws {
        try await withRegistry { registry in
            let id = UUID()
            let remote = HostConfig(id: id, displayName: "Remote", address: "1.1.1.1")
            let changed = HostConfig(id: id, displayName: "Changed", address: "2.2.2.2")
            await registry.applyBatch(
                [CloudSyncHostVersion(config: remote, modifiedAt: Date().addingTimeInterval(3_600))],
                confirmingDeletions: []
            )
            let storedOptional = await registry.modifiedAt(for: id)
            let stored = try XCTUnwrap(storedOptional)
            let versions = await registry.initialVersions(
                for: [changed],
                capturedAt: Date(),
                now: Date()
            )
            XCTAssertEqual(versions.count, 1)
            XCTAssertGreaterThan(versions[0].modifiedAt, stored)
        }
    }

    func testInitialSnapshotCapturedBeforeRemoteAcceptanceSkipsStaleHost() async throws {
        try await withRegistry { registry in
            let id = UUID()
            let remote = HostConfig(id: id, displayName: "Remote DNS", address: "1.1.1.1")
            let local = HostConfig(id: id, displayName: "Local DNS", address: "1.1.1.1")
            let capturedAt = Date().addingTimeInterval(-1)
            await registry.applyBatch(
                [CloudSyncHostVersion(config: remote, modifiedAt: Date().addingTimeInterval(120))],
                confirmingDeletions: []
            )

            let initial = await registry.initialVersions(for: [local], capturedAt: capturedAt)
            XCTAssertTrue(initial.isEmpty, "a host snapshot older than the remote accept must not upload")
        }
    }


    func testDeletedHostClearsBothVersionAndAcceptTime() async throws {
        try await withRegistry { registry in
            let remote = HostConfig(id: UUID(), displayName: "Remote DNS", address: "1.1.1.1")
            await registry.applyBatch(
                [CloudSyncHostVersion(config: remote, modifiedAt: Date())],
                confirmingDeletions: []
            )
            await registry.confirmDeletion(remote.id)

            let configAfterDeletion = await registry.config(for: remote.id)
            let modifiedAtAfterDeletion = await registry.modifiedAt(for: remote.id)
            XCTAssertNil(configAfterDeletion)
            XCTAssertNil(modifiedAtAfterDeletion)
            // A later re-add must not be treated as superseded by the
            // deletion's accept time.
            let reAdded = await registry.changedVersions(for: [remote], modifiedAt: Date())
            XCTAssertEqual(reAdded.count, 1)
        }
    }

    func testQueuedHostEditsAdvancePastUnconfirmedVersionsWithoutRecordingSuccess() async throws {
        try await withRegistry { registry in
            let remote = HostConfig(displayName: "Remote", address: "remote.example")
            let acceptedAt = Date().addingTimeInterval(3_600)
            await registry.applyBatch(
                [CloudSyncHostVersion(config: remote, modifiedAt: acceptedAt)],
                confirmingDeletions: []
            )
            let queuedAt = Date().addingTimeInterval(1)
            var firstEdit = remote
            firstEdit.displayName = "First edit"
            var secondEdit = remote
            secondEdit.displayName = "Second edit"

            let firstVersions = await registry.changedVersions(for: [firstEdit], modifiedAt: queuedAt)
            let secondVersions = await registry.changedVersions(
                for: [secondEdit], modifiedAt: queuedAt.addingTimeInterval(1)
            )
            let first = try XCTUnwrap(firstVersions.first)
            let second = try XCTUnwrap(secondVersions.first)
            XCTAssertGreaterThan(second.modifiedAt, first.modifiedAt)
            XCTAssertEqual(CloudSyncConflictResolver.resolve(local: first, remote: second), second)
            let acceptedConfig = await registry.config(for: remote.id)
            let acceptedTimestamp = await registry.modifiedAt(for: remote.id)
            XCTAssertEqual(acceptedConfig, remote, "queueing must not record an upload as successful")
            XCTAssertEqual(acceptedTimestamp, acceptedAt)

            let retried = await registry.changedVersions(
                for: [secondEdit], modifiedAt: queuedAt.addingTimeInterval(2)
            )
            XCTAssertEqual(retried.count, 1, "an unconfirmed host configuration must remain retryable")
            XCTAssertGreaterThan(try XCTUnwrap(retried.first).modifiedAt, second.modifiedAt)
        }
    }

    func testInitialHostVersionsShareMonotonicFloorWithQueuedEdits() async throws {
        try await withRegistry { registry in
            let remote = HostConfig(displayName: "Remote", address: "remote.example")
            await registry.applyBatch(
                [CloudSyncHostVersion(config: remote, modifiedAt: Date().addingTimeInterval(3_600))],
                confirmingDeletions: []
            )
            let now = Date().addingTimeInterval(1)
            var firstEdit = remote
            firstEdit.displayName = "Initial snapshot edit"
            var secondEdit = remote
            secondEdit.displayName = "Queued edit"
            var thirdEdit = remote
            thirdEdit.displayName = "Next initial snapshot edit"

            let first = await registry.initialVersions(for: [firstEdit], capturedAt: now, now: now)
            let second = await registry.changedVersions(for: [secondEdit], modifiedAt: now)
            let third = await registry.initialVersions(for: [thirdEdit], capturedAt: now, now: now)

            XCTAssertGreaterThan(try XCTUnwrap(second.first).modifiedAt, try XCTUnwrap(first.first).modifiedAt)
            XCTAssertGreaterThan(try XCTUnwrap(third.first).modifiedAt, try XCTUnwrap(second.first).modifiedAt)
            let acceptedConfig = await registry.config(for: remote.id)
            XCTAssertEqual(acceptedConfig, remote)
        }
    }

    func testRevertingToAcceptedConfigWhileEditIsUnconfirmedQueuesANewerVersion() async throws {
        try await withRegistry { registry in
            let remote = HostConfig(displayName: "Remote", address: "remote.example")
            await registry.applyBatch(
                [CloudSyncHostVersion(config: remote, modifiedAt: Date().addingTimeInterval(3_600))],
                confirmingDeletions: []
            )
            let queuedAt = Date().addingTimeInterval(1)
            var edit = remote
            edit.displayName = "Temporary edit"
            let queuedEdit = await registry.changedVersions(for: [edit], modifiedAt: queuedAt)
            let reverted = await registry.changedVersions(
                for: [remote], modifiedAt: queuedAt.addingTimeInterval(1)
            )

            XCTAssertEqual(reverted.count, 1, "a queued edit can reach a peer before its confirmation returns")
            if let reverted = reverted.first {
                XCTAssertGreaterThan(reverted.modifiedAt, try XCTUnwrap(queuedEdit.first).modifiedAt)
            }
        }
    }

    func testUnconfirmedHostVersionFloorSurvivesRegistryRecreation() async throws {
        let suite = "CloudSyncQueuedHostVersionRestart.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let registry = CloudSyncHostVersionRegistry(suiteName: suite)
        let remote = HostConfig(displayName: "Remote", address: "remote.example")
        let acceptedAt = Date().addingTimeInterval(3_600)
        await registry.applyBatch(
            [CloudSyncHostVersion(config: remote, modifiedAt: acceptedAt)],
            confirmingDeletions: []
        )
        var firstEdit = remote
        firstEdit.displayName = "Server save with lost acknowledgement"
        let firstVersions = await registry.changedVersions(for: [firstEdit], modifiedAt: Date())
        let first = try XCTUnwrap(firstVersions.first)
        var nextEdit = remote
        nextEdit.displayName = "Latest saved local configuration"

        let reloaded = CloudSyncHostVersionRegistry(suiteName: suite)
        let restoredConfig = await reloaded.config(for: remote.id)
        let restoredTimestamp = await reloaded.modifiedAt(for: remote.id)
        XCTAssertEqual(restoredConfig, remote, "reserving a wire timestamp must not record upload success")
        XCTAssertEqual(
            try XCTUnwrap(restoredTimestamp).timeIntervalSince1970,
            acceptedAt.timeIntervalSince1970,
            accuracy: 0.000_001
        )
        let nextVersions = await reloaded.initialVersions(for: [nextEdit], capturedAt: Date())
        let next = try XCTUnwrap(nextVersions.first)
        XCTAssertGreaterThan(next.modifiedAt, first.modifiedAt)
        XCTAssertEqual(CloudSyncConflictResolver.resolve(local: first, remote: next), next)
    }
}
