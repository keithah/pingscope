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

        let registry = CloudSyncHostVersionRegistry(suiteName: suiteName)
        let storedValue = await registry.modifiedAt(for: host.id)
        let stored = try XCTUnwrap(storedValue)

        XCTAssertLessThanOrEqual(
            stored.timeIntervalSinceNow,
            300,
            "a stored timestamp a year ahead must not survive the load clamp"
        )
        XCTAssertGreaterThan(
            stored.timeIntervalSinceNow,
            250,
            "supported peer-clock skew must keep its ordering across restart"
        )
        // And the local edit uploads: nothing was accepted this launch, so
        // no accept-time guard can hold it back.
        let versions = await registry.changedVersions(for: [host], modifiedAt: Date())
        XCTAssertEqual(versions.count, 1)
    }

    func testFastClockRemoteTimestampIsClampedWhenPersisted() async throws {
        let suiteName = "CloudSyncHostVersionRegistryTests.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }
        let registry = CloudSyncHostVersionRegistry(suiteName: suiteName)
        let remote = HostConfig(id: UUID(), displayName: "Remote DNS", address: "1.1.1.1")
        await registry.applyBatch(
            [CloudSyncHostVersion(config: remote, modifiedAt: Date().addingTimeInterval(60 * 60 * 24))],
            confirmingDeletions: []
        )

        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let persisted = try XCTUnwrap(
            defaults.dictionary(forKey: "PingScope.CloudSync.HostModifiedAt") as? [String: Double]
        )
        let stored = try XCTUnwrap(persisted[remote.id.uuidString])
        XCTAssertLessThanOrEqual(Date(timeIntervalSince1970: stored).timeIntervalSinceNow, 300)

        let reloaded = CloudSyncHostVersionRegistry(suiteName: suiteName)
        let reloadedValue = await reloaded.modifiedAt(for: remote.id)
        XCTAssertLessThanOrEqual(try XCTUnwrap(reloadedValue).timeIntervalSinceNow, 300)
    }

    func testFarFutureRemoteTimestampIsClampedAtAcceptance() async throws {
        try await withRegistry { registry in
            let id = UUID()
            let first = HostConfig(id: id, displayName: "Remote 1", address: "1.1.1.1")
            let second = HostConfig(id: id, displayName: "Remote 2", address: "1.1.1.1")
            await registry.applyBatch(
                [CloudSyncHostVersion(config: first, modifiedAt: Date().addingTimeInterval(60 * 60 * 24))],
                confirmingDeletions: []
            )
            let storedValue = await registry.modifiedAt(for: id)
            let stored = try XCTUnwrap(storedValue)
            XCTAssertLessThanOrEqual(stored.timeIntervalSinceNow, 301)

            await registry.applyBatch(
                [CloudSyncHostVersion(config: second, modifiedAt: Date().addingTimeInterval(400))],
                confirmingDeletions: []
            )
            let storedConfig = await registry.config(for: id)
            XCTAssertEqual(
                storedConfig?.displayName,
                "Remote 2",
                "a later remote edit must be accepted after an out-of-range timestamp is clamped"
            )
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

    func testFarFutureRemoteVersionsKeepOrderingForConflictResolution() async throws {
        try await withRegistry { registry in
            let id = UUID()
            let older = HostConfig(id: id, displayName: "Remote Older", address: "1.1.1.1")
            let newer = HostConfig(id: id, displayName: "Remote Newer", address: "1.1.1.1")
            let base = Date().addingTimeInterval(1_000)
            await registry.applyBatch(
                [CloudSyncHostVersion(config: older, modifiedAt: base)],
                confirmingDeletions: []
            )

            let storedLocal = await registry.modifiedAt(for: id)
            let localVersion = CloudSyncHostVersion(
                config: older,
                modifiedAt: try XCTUnwrap(storedLocal)
            )
            let remoteVersion = CloudSyncHostVersion(config: newer, modifiedAt: base.addingTimeInterval(100))

            XCTAssertEqual(CloudSyncConflictResolver.resolve(local: localVersion, remote: remoteVersion), remoteVersion)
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
}
