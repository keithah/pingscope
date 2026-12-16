import PingScopeCore
import XCTest
@testable import PingScopeCloudSync

/// The registry's supersede rules decide whether a local host edit ever
/// reaches iCloud, so they are pinned directly rather than through the
/// service's upload path.
final class CloudSyncHostVersionRegistryTests: XCTestCase {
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
            // future; the stale queued snapshot must still be rejected.
            let queuedOrder = CloudSyncUploadOrder.next()
            await registry.applyBatch(
                [CloudSyncHostVersion(config: remote, modifiedAt: Date().addingTimeInterval(120))],
                confirmingDeletions: []
            )

            let queuedBeforeAcceptance = Date().addingTimeInterval(-10)
            let local = HostConfig(id: id, displayName: "Local DNS", address: "1.1.1.1")
            let versions = await registry.changedVersions(
                for: [local],
                modifiedAt: queuedBeforeAcceptance,
                orderToken: queuedOrder
            )

            XCTAssertTrue(
                versions.isEmpty,
                "an upload queued before the remote acceptance must not overwrite it"
            )
        }
    }

    func testMatchingQueuedSnapshotIsObservedBeforeSkippingSoLaterRevertUploads() async throws {
        try await withRegistry { registry in
            let id = UUID()
            let hostA = HostConfig(id: id, displayName: "A", address: "1.1.1.1")
            let hostB = HostConfig(id: id, displayName: "B", address: "1.1.1.1")
            let base = Date(timeIntervalSince1970: 3_500)
            await registry.recordConfirmed(
                [CloudSyncHostVersion(config: hostA, modifiedAt: base.addingTimeInterval(90))],
                orderToken: CloudSyncUploadOrder.next()
            )
            // B and revert-to-A are both queued before a remote acceptance of B.
            let bOrder = CloudSyncUploadOrder.next()
            let revertOrder = CloudSyncUploadOrder.next()
            await registry.applyBatch(
                [CloudSyncHostVersion(config: hostB, modifiedAt: base.addingTimeInterval(100))],
                confirmingDeletions: []
            )

            let bPlan = await registry.uploadPlan(
                for: [hostB],
                modifiedAt: base.addingTimeInterval(95),
                orderToken: bOrder
            )
            XCTAssertTrue(bPlan.versions.isEmpty, "B matches the accepted remote config and is skipped")

            let revertPlan = await registry.uploadPlan(
                for: [hostA],
                modifiedAt: base.addingTimeInterval(120),
                orderToken: revertOrder
            )
            XCTAssertEqual(
                revertPlan.versions.map(\.config),
                [hostA],
                "the later local revert must upload instead of looking like an unedited stale batch"
            )
            XCTAssertFalse(revertPlan.skippedSupersededEdits)
        }
    }

    func testNonMutatingPreflightDoesNotPoisonRevertAfterRemoteAcceptance() async throws {
        try await withRegistry { registry in
            let id = UUID()
            let hostA = HostConfig(id: id, displayName: "A", address: "a.example")
            let hostB = HostConfig(id: id, displayName: "B", address: "b.example")
            let remote = HostConfig(id: id, displayName: "Remote", address: "remote.example")
            let base = Date(timeIntervalSince1970: 4_000)
            await registry.recordConfirmed(
                [CloudSyncHostVersion(config: hostA, modifiedAt: base.addingTimeInterval(90))],
                orderToken: CloudSyncUploadOrder.next()
            )
            // An earlier edit to B was planned but never confirmed.
            _ = await registry.uploadPlan(
                for: [hostB],
                modifiedAt: base.addingTimeInterval(100),
                orderToken: CloudSyncUploadOrder.next()
            )
            let revertOrder = CloudSyncUploadOrder.next()
            await registry.applyBatch(
                [CloudSyncHostVersion(config: remote, modifiedAt: base.addingTimeInterval(110))],
                confirmingDeletions: []
            )

            let revertModifiedAt = base.addingTimeInterval(120)
            let preflight = await registry.uploadPlan(
                for: [hostA],
                modifiedAt: revertModifiedAt,
                orderToken: revertOrder,
                recordObserved: false
            )
            XCTAssertEqual(preflight.versions.map(\.config), [hostA])

            let admission = await registry.uploadPlan(
                for: [hostA],
                modifiedAt: revertModifiedAt,
                orderToken: revertOrder
            )
            XCTAssertEqual(
                admission.versions.map(\.config),
                [hostA],
                "a non-mutating preflight must not make the admission plan treat the revert as unedited"
            )
        }
    }

    func testPreflightRecordsObservedRemoteConfigEvenWhenAnotherHostUploads() async throws {
        try await withRegistry { registry in
            let hostID = UUID()
            let hostA = HostConfig(id: hostID, displayName: "A", address: "a.example")
            let hostB = HostConfig(id: hostID, displayName: "B", address: "b.example")
            let remoteB = HostConfig(id: hostID, displayName: "Remote B", address: "b.example")
            let otherID = UUID()
            let otherA = HostConfig(id: otherID, displayName: "Other A", address: "one.example")
            let otherB = HostConfig(id: otherID, displayName: "Other B", address: "two.example")
            let base = Date(timeIntervalSince1970: 4_500)
            await registry.recordConfirmed(
                [
                    CloudSyncHostVersion(config: hostA, modifiedAt: base.addingTimeInterval(90)),
                    CloudSyncHostVersion(config: otherA, modifiedAt: base.addingTimeInterval(90)),
                ],
                orderToken: CloudSyncUploadOrder.next()
            )
            let mixedOrder = CloudSyncUploadOrder.next()
            let revertOrder = CloudSyncUploadOrder.next()
            await registry.applyBatch(
                [CloudSyncHostVersion(config: remoteB, modifiedAt: base.addingTimeInterval(100))],
                confirmingDeletions: []
            )

            // Mixed batch: host snapshot already matches accepted remote B (no
            // upload) while another host needs upload; preflight must still
            // record B as observed.
            let mixed = await registry.uploadPlan(
                for: [remoteB, otherB],
                modifiedAt: base.addingTimeInterval(105),
                orderToken: mixedOrder,
                recordObserved: false
            )
            XCTAssertEqual(mixed.versions.map(\.config), [otherB])

            let revert = await registry.uploadPlan(
                for: [hostA],
                modifiedAt: base.addingTimeInterval(120),
                orderToken: revertOrder
            )
            XCTAssertEqual(
                revert.versions.map(\.config),
                [hostA],
                "matching accepted remote config recorded during a mixed preflight must let a newer revert upload"
            )
        }
    }

    func testStaleQueuedSnapshotStaysUneditedWhenLaterNoopObservesRemoteConfig() async throws {
        try await withRegistry { registry in
            let id = UUID()
            let hostA = HostConfig(id: id, displayName: "A", address: "a.example")
            let remoteB = HostConfig(id: id, displayName: "B", address: "b.example")
            let base = Date(timeIntervalSince1970: 4_700)
            await registry.recordConfirmed(
                [CloudSyncHostVersion(config: hostA, modifiedAt: base.addingTimeInterval(90))],
                orderToken: CloudSyncUploadOrder.next()
            )
            let staleQueuedOrder = CloudSyncUploadOrder.next()
            await registry.applyBatch(
                [CloudSyncHostVersion(config: remoteB, modifiedAt: base.addingTimeInterval(100))],
                confirmingDeletions: []
            )
            // A later no-op enable snapshot sees the accepted remote B.
            let noopOrder = CloudSyncUploadOrder.next()
            await registry.recordObservedCurrentConfigs([remoteB], orderToken: noopOrder)

            let admission = await registry.uploadPlan(
                for: [hostA],
                modifiedAt: base.addingTimeInterval(150),
                orderToken: staleQueuedOrder
            )
            XCTAssertTrue(
                admission.versions.isEmpty,
                "a queued snapshot older than a later no-op observation must stay dropped as unedited even with a later timestamp"
            )
        }
    }

    func testConflictResolverOrdersTwoClampedVersionsByOriginalTimestamps() {
        let host = localHost()
        let base = Date(timeIntervalSince1970: 5_000)
        let newerLocal = CloudSyncHostVersion(
            config: host,
            modifiedAt: base.addingTimeInterval(300),
            originalModifiedAt: base.addingTimeInterval(86_400)
        )
        let olderRemote = CloudSyncHostVersion(
            config: host,
            modifiedAt: base.addingTimeInterval(310),
            originalModifiedAt: base.addingTimeInterval(7_200)
        )
        XCTAssertEqual(
            CloudSyncConflictResolver.resolve(local: newerLocal, remote: olderRemote),
            newerLocal,
            "an older remote edit received later must not beat a newer locally clamped edit"
        )
        let newerRemote = CloudSyncHostVersion(
            config: host,
            modifiedAt: base.addingTimeInterval(310),
            originalModifiedAt: base.addingTimeInterval(90_000)
        )
        XCTAssertEqual(
            CloudSyncConflictResolver.resolve(local: newerLocal, remote: newerRemote),
            newerRemote
        )
    }

    func testEditQueuedAfterRemoteAcceptanceStillUploads() async throws {
        try await withRegistry { registry in
            let id = UUID()
            let remote = HostConfig(id: id, displayName: "Remote DNS", address: "1.1.1.1")
            await registry.applyBatch(
                [CloudSyncHostVersion(config: remote, modifiedAt: Date().addingTimeInterval(120))],
                confirmingDeletions: []
            )

            // The user edits after the remote version landed. A wall-clock
            // timestamp comparison would lie after clock skew, but the
            // monotonic order token captured after acceptance must upload.
            let queuedAfterAcceptance = Date().addingTimeInterval(5)
            let queuedOrder = CloudSyncUploadOrder.next()
            let local = HostConfig(id: id, displayName: "Local DNS", address: "1.1.1.1")
            let versions = await registry.changedVersions(
                for: [local],
                modifiedAt: queuedAfterAcceptance,
                orderToken: queuedOrder
            )

            XCTAssertEqual(versions.count, 1, "a later local edit must upload")
        }
    }

    func testEditQueuedAfterAcceptanceUploadsEvenWhenWallClockStepsBackwards() async throws {
        try await withRegistry { registry in
            let id = UUID()
            let remote = HostConfig(id: id, displayName: "Remote DNS", address: "1.1.1.1")
            await registry.applyBatch(
                [CloudSyncHostVersion(config: remote, modifiedAt: Date().addingTimeInterval(120))],
                confirmingDeletions: []
            )
            let queuedOrder = CloudSyncUploadOrder.next()
            let local = HostConfig(id: id, displayName: "Local DNS", address: "1.1.1.1")

            // The wall clock stepped back an hour after acceptance; the edit
            // was captured after acceptance and must still upload.
            let versions = await registry.changedVersions(
                for: [local],
                modifiedAt: Date().addingTimeInterval(-3_600),
                orderToken: queuedOrder
            )
            XCTAssertEqual(versions.count, 1)
        }
    }

    func testPendingLocalEditWithLaterModifiedDateWinsOverAcceptedRemote() async throws {
        try await withRegistry { registry in
            let id = UUID()
            let confirmed = HostConfig(id: id, displayName: "Confirmed", address: "1.1.1.1")
            let pending = HostConfig(id: id, displayName: "Pending Local", address: "1.1.1.1")
            let remote = HostConfig(id: id, displayName: "Remote", address: "1.1.1.1")
            let base = Date(timeIntervalSince1970: 1_000)
            await registry.recordConfirmed(
                [CloudSyncHostVersion(config: confirmed, modifiedAt: base.addingTimeInterval(90))],
                orderToken: CloudSyncUploadOrder.next()
            )
            let pendingOrder = CloudSyncUploadOrder.next()
            await registry.applyBatch(
                [CloudSyncHostVersion(config: remote, modifiedAt: base.addingTimeInterval(100))],
                confirmingDeletions: []
            )

            let newerLocal = await registry.changedVersions(
                for: [pending],
                modifiedAt: base.addingTimeInterval(110),
                orderToken: pendingOrder
            )
            XCTAssertEqual(
                newerLocal.map(\.config),
                [pending],
                "a pending local edit with a later modifiedAt must upload even though it was queued before the remote accept"
            )

            let olderPlan = await registry.uploadPlan(
                for: [pending],
                modifiedAt: base.addingTimeInterval(95),
                orderToken: pendingOrder
            )
            XCTAssertTrue(
                olderPlan.versions.isEmpty,
                "a pending edit older than the accepted remote version stays superseded"
            )
            XCTAssertTrue(
                olderPlan.skippedSupersededEdits,
                "a skipped edit must be reported so uploadHosts cannot claim success"
            )
            let newerPlan = await registry.uploadPlan(
                for: [pending],
                modifiedAt: base.addingTimeInterval(110),
                orderToken: pendingOrder
            )
            XCTAssertFalse(newerPlan.skippedSupersededEdits)
        }
    }

    func testQueuedRevertToConfirmedConfigWinsOverNewerRemoteAccept() async throws {
        try await withRegistry { registry in
            let id = UUID()
            let hostA = HostConfig(id: id, displayName: "A", address: "1.1.1.1")
            let hostB = HostConfig(id: id, displayName: "B", address: "1.1.1.1")
            let remote = HostConfig(id: id, displayName: "Remote", address: "1.1.1.1")
            let base = Date(timeIntervalSince1970: 3_000)
            await registry.recordConfirmed(
                [CloudSyncHostVersion(config: hostA, modifiedAt: base.addingTimeInterval(90))],
                orderToken: CloudSyncUploadOrder.next()
            )
            // User edits A -> B; that upload fails after being planned.
            _ = await registry.uploadPlan(
                for: [hostB],
                modifiedAt: base.addingTimeInterval(100),
                orderToken: CloudSyncUploadOrder.next()
            )
            // A revert A is queued before a remote accept.
            let revertOrder = CloudSyncUploadOrder.next()
            await registry.applyBatch(
                [CloudSyncHostVersion(config: remote, modifiedAt: base.addingTimeInterval(110))],
                confirmingDeletions: []
            )

            let plan = await registry.uploadPlan(
                for: [hostA],
                modifiedAt: base.addingTimeInterval(120),
                orderToken: revertOrder
            )

            XCTAssertEqual(
                plan.versions.map(\.config),
                [hostA],
                "a queued A -> B -> A revert is a real local edit and must win when newer than the accepted remote"
            )
            XCTAssertFalse(plan.skippedSupersededEdits)
        }
    }

    func testUneditedHostIsExcludedAfterRemoteAcceptWithLaterBatchTimestamp() async throws {
        try await withRegistry { registry in
            let id = UUID()
            let oldLocal = HostConfig(id: id, displayName: "Old Local", address: "1.1.1.1")
            let remote = HostConfig(id: id, displayName: "Remote", address: "1.1.1.1")
            let base = Date(timeIntervalSince1970: 2_000)
            await registry.recordConfirmed(
                [CloudSyncHostVersion(config: oldLocal, modifiedAt: base.addingTimeInterval(90))],
                orderToken: CloudSyncUploadOrder.next()
            )
            let pendingOrder = CloudSyncUploadOrder.next()
            await registry.applyBatch(
                [CloudSyncHostVersion(config: remote, modifiedAt: base.addingTimeInterval(100))],
                confirmingDeletions: []
            )

            let plan = await registry.uploadPlan(
                for: [oldLocal],
                modifiedAt: base.addingTimeInterval(500),
                orderToken: pendingOrder
            )

            XCTAssertTrue(
                plan.versions.isEmpty,
                "an unedited host in a queued batch must not overwrite a newer accepted remote edit using the batch timestamp"
            )
            XCTAssertFalse(plan.skippedSupersededEdits)
        }
    }

    func testConfirmedUploadCapturedBeforeRemoteAcceptKeepsGuardForPendingUploads() async throws {
        try await withRegistry { registry in
            let id = UUID()
            let remote = HostConfig(id: id, displayName: "Remote DNS", address: "1.1.1.1")
            let host = HostConfig(id: id, displayName: "Local DNS", address: "1.1.1.1")
            let pending = HostConfig(id: id, displayName: "Older Pending", address: "1.1.1.1")
            let staleOrder = CloudSyncUploadOrder.next()
            let queuedBeforeAccept = CloudSyncUploadOrder.next()
            await registry.applyBatch(
                [CloudSyncHostVersion(config: remote, modifiedAt: Date().addingTimeInterval(120))],
                confirmingDeletions: []
            )
            // The local upload was captured before the remote acceptance and
            // confirmed late; the registry matches what CloudKit stored, but
            // the accept guard must remain for older queued snapshots.
            await registry.recordConfirmed(
                [CloudSyncHostVersion(config: host, modifiedAt: Date().addingTimeInterval(5))],
                orderToken: staleOrder
            )
            let recorded = await registry.config(for: host.id)
            XCTAssertEqual(recorded?.displayName, "Local DNS")
            let superseded = await registry.changedVersions(
                for: [pending],
                modifiedAt: Date(),
                orderToken: queuedBeforeAccept
            )
            XCTAssertTrue(
                superseded.isEmpty,
                "a still-pending upload captured before the accept must stay guarded"
            )
        }
    }

    func testLaterConfirmedUploadKeepsPreAcceptSnapshotGuarded() async throws {
        try await withRegistry { registry in
            let id = UUID()
            let remote = HostConfig(id: id, displayName: "Remote DNS", address: "1.1.1.1")
            let stalePending = HostConfig(id: id, displayName: "Stale Pending", address: "1.1.1.1")
            let host = HostConfig(id: id, displayName: "Local DNS", address: "1.1.1.1")
            let beforeAccept = CloudSyncUploadOrder.next()
            await registry.applyBatch(
                [CloudSyncHostVersion(config: remote, modifiedAt: Date().addingTimeInterval(120))],
                confirmingDeletions: []
            )
            let afterAccept = CloudSyncUploadOrder.next()
            await registry.recordConfirmed(
                [CloudSyncHostVersion(config: host, modifiedAt: Date().addingTimeInterval(5))],
                orderToken: afterAccept
            )
            let recorded = await registry.config(for: host.id)
            XCTAssertEqual(recorded?.displayName, "Local DNS")
            // A later confirmation must not allow an older pre-accept
            // snapshot to upload over the newer confirmed local state.
            let stillBlocked = await registry.changedVersions(
                for: [stalePending],
                modifiedAt: Date().addingTimeInterval(600),
                orderToken: beforeAccept
            )
            XCTAssertTrue(stillBlocked.isEmpty)
        }
    }

    func testLoadClampPreservesValidPeerClockSkew() async throws {
        let suiteName = "CloudSyncHostVersionRegistryTests.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }
        let host = localHost()
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let validSkewed = Date().addingTimeInterval(240).timeIntervalSince1970
        defaults.set([host.id.uuidString: validSkewed], forKey: "PingScope.CloudSync.HostModifiedAt")

        let registry = CloudSyncHostVersionRegistry(suiteName: suiteName)
        let storedValue = await registry.modifiedAt(for: host.id)
        let stored = try XCTUnwrap(storedValue)

        let age = stored.timeIntervalSinceNow
        XCTAssertGreaterThan(
            age,
            180,
            "valid peer skew within the 300s ceiling must survive a relaunch, not be clamped to now"
        )
        XCTAssertLessThanOrEqual(age, 300)
    }

    func testPoisonedFutureStoredTimestampIsClampedAtLoad() async throws {
        let suiteName = "CloudSyncHostVersionRegistryTests.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }
        let host = localHost()
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let poisoned = Date().addingTimeInterval(60 * 60 * 24 * 365).timeIntervalSince1970
        defaults.set([host.id.uuidString: poisoned], forKey: "PingScope.CloudSync.HostModifiedAt")

        let registry = CloudSyncHostVersionRegistry(suiteName: suiteName)
        let storedValue = await registry.modifiedAt(for: host.id)
        let stored = try XCTUnwrap(storedValue)

        XCTAssertLessThanOrEqual(
            stored.timeIntervalSinceNow,
            300,
            "a stored timestamp a year ahead must not survive the load clamp"
        )
        let persistedAfterRepair = try XCTUnwrap(
            (defaults.dictionary(forKey: "PingScope.CloudSync.HostModifiedAt") as? [String: Double])?[host.id.uuidString]
        )
        XCTAssertLessThanOrEqual(
            Date(timeIntervalSince1970: persistedAfterRepair).timeIntervalSinceNow,
            300,
            "the clamped startup timestamp must be persisted so relaunches cannot re-extend the skew"
        )
        // And the local edit uploads: nothing was accepted this launch, so
        // no accept-time guard can hold it back.
        let versions = await registry.changedVersions(for: [host], modifiedAt: Date())
        XCTAssertEqual(versions.count, 1)
    }

    func testFastClockRemoteTimestampIsClampedOnAccept() async throws {
        let suiteName = "CloudSyncHostVersionRegistryTests.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let registry = CloudSyncHostVersionRegistry(suiteName: suiteName)
        let remote = HostConfig(id: UUID(), displayName: "Remote DNS", address: "1.1.1.1")
        await registry.applyBatch(
            [CloudSyncHostVersion(config: remote, modifiedAt: Date().addingTimeInterval(60 * 60 * 24))],
            confirmingDeletions: []
        )

        let storedValue = await registry.modifiedAt(for: remote.id)
        let stored = try XCTUnwrap(storedValue)
        XCTAssertLessThanOrEqual(stored.timeIntervalSinceNow, 300)
        let persisted = try XCTUnwrap(
            (defaults.dictionary(forKey: "PingScope.CloudSync.HostModifiedAt") as? [String: Double])?[remote.id.uuidString]
        )
        XCTAssertLessThanOrEqual(
            Date(timeIntervalSince1970: persisted).timeIntervalSinceNow,
            300,
            "applyBatch must persist the bounded acceptance timestamp, not only clamp on read"
        )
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
}
