import XCTest
@testable import PingScope
import PingScopeCore
import PingScopeCloudSync

final class HostConfigPersistenceTests: XCTestCase {

    @MainActor
    func testMacInitialPersistedSnapshotDoesNotReserveAnUnchangedHostEdit() async throws {
        let suite = "MacInitialHostObservation.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let host = HostConfig(id: UUID(), displayName: "Persisted edge", address: "persisted.example")
        let store = UserDefaultsSharedHostStore(defaults: defaults, legacyPlatform: .macOS)
        try store.save(SharedHostStoreState(hosts: [host], primaryHostID: host.id))
        let runtime = PingRuntime(
            hostStore: HostStore(defaultHosts: [host], primaryHostID: host.id),
            scheduler: MeasurementScheduler(probeFactory: DefaultProbeFactory())
        )
        let uploads = MacHostUploadRecorder()
        let model = PingScopeModel(
            cloudSyncDefaultsSuiteName: suite,
            runtimeOverride: runtime,
            historyDatabaseURL: directory.appendingPathComponent("History.sqlite"),
            cloudHostUploadObserver: uploads.record
        )
        let firstSnapshot = expectation(description: "initial persisted snapshot finished processing")
        model.onMenuStateChanged = { _ in firstSnapshot.fulfill() }
        model.startRuntimeSubscriptions()
        await fulfillment(of: [firstSnapshot], timeout: 2)
        model.onMenuStateChanged = nil
        await model.waitForCloudHostUploads()

        XCTAssertFalse(model.isCloudSyncEnabled)
        XCTAssertEqual(store.load().state?.hosts, [host])
        XCTAssertTrue(uploads.values().isEmpty,
                      "observing unchanged persisted hosts must not create a new local edit before first enable")

        // An actual Save is still local intent even without accepted cloud
        // metadata and while sync is off. No scheduler or cloud startup is used.
        model.loadDraft(from: host)
        model.draftNotificationPolicy = .muted
        model.addDraftHost()
        await model.waitForHostMutationCommits()
        await model.waitForCloudHostUploads()
        var edited = host
        edited.notifications = .muted
        XCTAssertEqual(uploads.values().last, [edited])
        XCTAssertEqual(store.load().state?.hosts, [edited])
        model.stop()
        await runtime.stop()
        await model.waitForCloudHostUploads()
    }
    @MainActor
    func testDeletingLastHostAfterFailedUploadStillQueuesEmptySnapshot() async throws {
        let suite = "MacFailedUploadLastDeletion.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let host = HostConfig(id: UUID(), displayName: "Edge", address: "edge.example")
        let sharedStore = UserDefaultsSharedHostStore(defaults: defaults, legacyPlatform: .macOS)
        try sharedStore.save(SharedHostStoreState(hosts: [host], primaryHostID: host.id))
        let runtime = PingRuntime(
            hostStore: HostStore(defaultHosts: [host], primaryHostID: host.id),
            scheduler: MeasurementScheduler(probeFactory: DefaultProbeFactory())
        )
        let uploads = MacHostUploadRecorder()
        let model = PingScopeModel(
            cloudSyncDefaultsSuiteName: suite,
            runtimeOverride: runtime,
            historyDatabaseURL: directory.appendingPathComponent("History.sqlite"),
            cloudHostUploadObserver: uploads.record
        )

        model.loadDraft(from: host)
        model.draftNotificationPolicy = .muted
        model.addDraftHost()
        await model.waitForHostMutationCommits()
        // Sync is disabled in this isolated suite, so this completes the
        // failed upload and its cache invalidation without a cloud request.
        await model.waitForCloudHostUploads()
        var edited = host
        edited.notifications = .muted
        XCTAssertEqual(uploads.values(), [[edited]])

        model.deleteHost(host.id)
        await model.waitForHostMutationCommits()
        await model.waitForCloudHostUploads()

        XCTAssertEqual(model.snapshot.hosts, [])
        XCTAssertEqual(sharedStore.load().state?.hosts, [])
        XCTAssertEqual(uploads.values(), [[edited], []], "The deletion must reach the tombstone/upload queue")
    }

    func testConsecutiveMacEditsPreserveRemoteChangesUntilRuntimeAdoptsThem() throws {
        let suite = "MacQueuedCloudMerge.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let shared = UserDefaultsSharedHostStore(defaults: defaults, legacyPlatform: .macOS)
        var local = HostConfig(displayName: "Local", address: "local.example")
        let peer = HostConfig(displayName: "Peer", address: "peer.example")
        let added = HostConfig(displayName: "New", address: "new.example")
        try shared.save(SharedHostStoreState(hosts: [local, peer], primaryHostID: local.id))
        let persistence = HostConfigPersistence(defaults: defaults)
        _ = persistence.loadInitialConfiguration { _ in }
        var changedPeer = peer
        changedPeer.displayName = "From iCloud"
        let accepted = SharedHostStoreState(
            hosts: [local, changedPeer, added], primaryHostID: added.id, selectedHostID: added.id
        )
        try shared.save(accepted)

        // Both local edits finish before the queued iCloud callback updates the runtime.
        for name in ["First", "Second"] {
            local.displayName = name
            let snapshot = RuntimeSnapshot(hosts: [local, peer], primaryHostID: local.id, healthByHost: [:], samplesByHost: [:])
            let saved = try XCTUnwrap(persistence.persist(snapshot, logger: { _ in }))
            XCTAssertEqual(saved.hosts.map(\.displayName), [name, changedPeer.displayName, added.displayName])
            XCTAssertEqual(saved.primaryHostID, added.id)
            XCTAssertEqual(saved.selectedHostID, added.id)
        }
        let adopted = persistence.resolveAcceptedHostState(accepted)
        persistence.commitAcceptedHostState(adopted, primaryIsExplicit: false)
        let delete = RuntimeSnapshot(hosts: [local, changedPeer], primaryHostID: local.id, healthByHost: [:], samplesByHost: [:])
        let saved = try XCTUnwrap(persistence.persist(delete, logger: { _ in }))
        XCTAssertEqual(saved.hosts, [local, changedPeer], "A real deletion after adoption must still take effect")
    }

    func testMacPersistenceReturnsActualSanitizedStateWritten() throws {
        let suite = "HostConfigPersistenceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let initialHosts = (0..<60).map { index in
            HostConfig(id: UUID(), displayName: "Initial \(index)", address: "initial-\(index).example")
        }
        let shared = UserDefaultsSharedHostStore(defaults: defaults, legacyPlatform: .macOS)
        try shared.save(SharedHostStoreState(hosts: initialHosts, primaryHostID: initialHosts[0].id))
        let persistence = HostConfigPersistence(defaults: defaults)
        _ = persistence.loadInitialConfiguration { _ in }

        let remoteAdded = (0..<4).map { index in
            HostConfig(id: UUID(), displayName: "Remote \(index)", address: "remote-\(index).example")
        }
        try shared.save(SharedHostStoreState(hosts: initialHosts + remoteAdded, primaryHostID: initialHosts[0].id))

        let localAdded = (0..<4).map { index in
            HostConfig(id: UUID(), displayName: "Local \(index)", address: "local-\(index).example")
        }
        let localHosts = initialHosts + localAdded
        let persisted = try XCTUnwrap(persistence.persist(
            RuntimeSnapshot(
                hosts: localHosts,
                primaryHostID: localHosts[0].id,
                healthByHost: [:],
                samplesByHost: [:]
            ),
            logger: { _ in }
        ))

        let stored = try XCTUnwrap(shared.load().state)
        XCTAssertLessThanOrEqual(persisted.hosts.count, 64)
        XCTAssertEqual(persisted, stored, "persistence baseline/return must match the sanitized state actually written")
    }

    func testMacCloudHostCacheSeededFromLaunchHostsSkipsUnchangedInitialSnapshot() {
        let host = HostConfig(id: UUID(), displayName: "A", address: "a.example")
        let cache = CloudHostSyncCache(loadedHosts: [host])
        XCTAssertFalse(
            cache.needsUpload(hostsByID: [host.id: host]),
            "launch snapshot with unchanged loaded hosts must not race an upload before remote fetch"
        )
        var edited = host
        edited.address = "b.example"
        XCTAssertTrue(cache.needsUpload(hostsByID: [host.id: edited]))
    }

    func testMacCloudHostCacheSuppressesSnapshotRetryUntilHostStateChanges() {
        let id = UUID()
        let hostA = HostConfig(id: id, displayName: "A", address: "a.example")
        let hostB = HostConfig(id: id, displayName: "B", address: "a.example")
        var cache = CloudHostSyncCache(loadedIDs: [])

        let queuedA = cache.recordQueued(hosts: [hostA])
        let queuedB = cache.recordQueued(hosts: [hostB])
        cache.recordUploadFinished(queuedA, uploaded: false)
        cache.recordUploadFinished(queuedB, uploaded: false)

        XCTAssertFalse(cache.needsUpload(hostsByID: [id: hostB]), "unchanged snapshots must not retry a failed upload")
        XCTAssertTrue(cache.needsUpload(hostsByID: [id: hostA]), "changing back to another config retries")

        let confirmedA = cache.recordQueued(hosts: [hostA])
        cache.recordUploadFinished(confirmedA, uploaded: true)
        XCTAssertFalse(cache.needsUpload(hostsByID: [id: hostA]), "confirmed A stays deduped")
        let failedB = cache.recordQueued(hosts: [hostB])
        cache.recordUploadFinished(failedB, uploaded: false)

        XCTAssertFalse(cache.needsUpload(hostsByID: [id: hostB]), "failed B stays deduped until state changes")
        XCTAssertTrue(cache.needsUpload(hostsByID: [id: hostA]), "changing back to A is a state change and retries")
    }

    func testMacCloudHostCacheRetriesFailedUploadWithBackoff() {
        let id = UUID()
        let host = HostConfig(id: id, displayName: "A", address: "a.example")
        let base = ContinuousClock.now
        var cache = CloudHostSyncCache(loadedIDs: [])

        let first = cache.recordQueued(hosts: [host])
        cache.recordUploadFinished(first, uploaded: false, now: base)
        XCTAssertFalse(cache.needsUpload(hostsByID: [id: host], retryEnabled: false, now: base.advanced(by: .seconds(600))))
        XCTAssertTrue(cache.needsUpload(hostsByID: [:], retryEnabled: false, now: base))
        XCTAssertFalse(cache.needsUpload(hostsByID: [id: host], now: base.advanced(by: .seconds(1))))
        XCTAssertTrue(cache.needsUpload(hostsByID: [id: host], now: base.advanced(by: .seconds(3))))

        let retry = cache.recordQueued(hosts: [host])
        cache.recordUploadFinished(retry, uploaded: false, now: base.advanced(by: .seconds(3)))
        XCTAssertFalse(cache.needsUpload(hostsByID: [id: host], now: base.advanced(by: .seconds(6))))
        XCTAssertTrue(cache.needsUpload(hostsByID: [id: host], now: base.advanced(by: .seconds(8))))

        let success = cache.recordQueued(hosts: [host])
        cache.recordUploadFinished(success, uploaded: true, now: base.advanced(by: .seconds(8)))
        XCTAssertFalse(cache.needsUpload(hostsByID: [id: host], now: base.advanced(by: .seconds(1_000))))
    }

    func testMacCloudHostCacheRetryReusesOriginalModifiedAtAndOrderToken() {
        let id = UUID()
        let host = HostConfig(id: id, displayName: "A", address: "a.example")
        let base = Date(timeIntervalSince1970: 10_000)
        var cache = CloudHostSyncCache(loadedIDs: [])

        let originalOrder = CloudSyncHostSnapshotOrder()
        let first = cache.prepareUpload(hosts: [host], now: base, nextOrderToken: { originalOrder })
        XCTAssertEqual(first.modifiedAt, base)
        XCTAssertEqual(first.orderToken, originalOrder)
        let start = ContinuousClock.now
        cache.recordUploadFinished(first.snapshot, uploaded: false, now: start)

        let retryNow = base.addingTimeInterval(3)
        XCTAssertTrue(cache.needsUpload(hostsByID: [id: host], now: start.advanced(by: .seconds(3))))
        let retry = cache.prepareUpload(hosts: [host], now: retryNow)
        XCTAssertEqual(retry.modifiedAt, base, "retrying the same failed state must keep its edit time")
        XCTAssertEqual(retry.orderToken, originalOrder, "retrying must keep its original monotonic order token")
        cache.recordUploadFinished(retry.snapshot, uploaded: false, now: start.advanced(by: .seconds(3)))

        let edited = HostConfig(id: id, displayName: "B", address: "a.example")
        let fresh = cache.prepareUpload(
            hosts: [edited],
            now: base.addingTimeInterval(5)
        )
        XCTAssertEqual(fresh.modifiedAt, base.addingTimeInterval(5))
        XCTAssertNotEqual(fresh.orderToken, originalOrder)
    }

    func testMacCloudHostCacheKeepsUnrelatedUploadAcrossRemoteEdits() {
        let a = HostConfig(displayName: "A", address: "a.example")
        let b = HostConfig(displayName: "B", address: "b.example")
        var edited = a
        edited.displayName = "Local"
        var remote = b
        remote.displayName = "Remote"
        for wasInFlight in [false, true] {
            var cache = CloudHostSyncCache(loadedHosts: [a, b])
            let start = ContinuousClock.now
            let queued = cache.prepareUpload(hosts: [edited, b])
            if !wasInFlight { cache.recordUploadFinished(queued.snapshot, uploaded: false, now: start) }
            cache.recordAccepted(hosts: [edited, remote])
            if wasInFlight { cache.recordUploadFinished(queued.snapshot, uploaded: false, now: start) }
            let current = [a.id: edited, b.id: remote]
            XCTAssertFalse(cache.needsUpload(hostsByID: current, now: start))
            XCTAssertTrue(cache.needsUpload(hostsByID: current, now: start.advanced(by: .seconds(3))))
            let retry = cache.prepareUpload(hosts: [edited, remote])
            XCTAssertEqual(retry.modifiedAt, queued.modifiedAt)
            XCTAssertEqual(retry.orderToken, queued.orderToken)
            XCTAssertEqual(retry.snapshot.hostsByID, current)
            cache.recordAccepted(hosts: [a, remote])
            cache.recordUploadFinished(retry.snapshot, uploaded: false, now: start)
            XCTAssertFalse(cache.needsUpload(hostsByID: [a.id: a, b.id: remote], now: start.advanced(by: .seconds(60))))
        }
    }

    func testMacCloudHostCacheAcceptedStateWinsOverLateCapture() {
        let id = UUID()
        let remote = HostConfig(id: id, displayName: "Remote", address: "a.example")
        let local = HostConfig(id: id, displayName: "Local", address: "a.example")
        var cache = CloudHostSyncCache(loadedIDs: [])

        let staleLocal = cache.recordQueued(hosts: [local])
        cache.recordAccepted(hosts: [remote])
        cache.recordUploadFinished(staleLocal, uploaded: true)

        XCTAssertFalse(cache.needsUpload(hostsByID: [id: remote]))
        let newerLocal = cache.recordQueued(hosts: [local])
        cache.recordUploadFinished(newerLocal, uploaded: false)

        // A failed newer snapshot stays deduped; changing state retries.
        XCTAssertFalse(cache.needsUpload(hostsByID: [id: local]))
        XCTAssertTrue(cache.needsUpload(hostsByID: [id: remote]))
    }

    func testMacCloudHostCacheFailedDeletionRetriesOnStateChange() {
        let id = UUID()
        var cache = CloudHostSyncCache(loadedIDs: [id])
        XCTAssertTrue(
            cache.needsUpload(hostsByID: [:]),
            "deleting the last host before any upload must not be swallowed by an empty dictionary match"
        )
        let deletion = cache.recordQueued(hosts: [])
        XCTAssertEqual(deletion.deletedIDs, [id])
        cache.recordUploadFinished(deletion, uploaded: false)

        XCTAssertFalse(cache.needsUpload(hostsByID: [:]), "unchanged snapshots do not retry the failed deletion")
        let other = HostConfig(displayName: "Other", address: "other.example")
        XCTAssertTrue(cache.needsUpload(hostsByID: [other.id: other]), "a host-state change retries")
    }

    func testMacPersistenceMigratesLegacyHostsToSharedStoreOnSuccessfulPersist() throws {
        let suiteName = "HostConfigPersistenceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let hosts = [
            HostConfig(id: UUID(), displayName: "Router", address: "192.168.1.1", tier: .localGateway),
            HostConfig(id: UUID(), displayName: "Office", address: "office.example", tier: .remoteService),
            HostConfig(id: UUID(), displayName: "DNS", address: "9.9.9.9", tier: .upstream)
        ]
        defaults.set(try JSONEncoder().encode(hosts), forKey: SharedHostStoreKeys.macHosts)
        defaults.primaryHostID = hosts[1].id
        let persistence = HostConfigPersistence(defaults: defaults)

        let loaded = persistence.loadInitialConfiguration { _ in }

        XCTAssertEqual(loaded.hosts, hosts)
        XCTAssertEqual(loaded.primaryHostID, hosts[1].id)
        XCTAssertNil(defaults.data(forKey: SharedHostStoreKeys.current))

        persistence.persist(
            RuntimeSnapshot(hosts: hosts, primaryHostID: hosts[1].id, healthByHost: [:], samplesByHost: [:])
        ) { _ in }

        let sharedData = try XCTUnwrap(defaults.data(forKey: SharedHostStoreKeys.current))
        XCTAssertEqual(
            try SharedHostStoreCodec.decode(sharedData),
            SharedHostStoreState(hosts: hosts, primaryHostID: hosts[1].id)
        )
        XCTAssertNotNil(defaults.data(forKey: SharedHostStoreKeys.macHosts))
    }

    func testCloudflareMigrationGateLatchesAfterFirstSuccessfulSaveWithoutLegacyHost() throws {
        let suiteName = "HostConfigPersistenceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let hosts = [HostConfig(id: UUID(), displayName: "Quad9", address: "9.9.9.9")]
        let persistence = HostConfigPersistence(defaults: defaults)
        _ = persistence.loadInitialConfiguration { _ in }

        persistence.persist(
            RuntimeSnapshot(hosts: hosts, primaryHostID: hosts[0].id, healthByHost: [:], samplesByHost: [:])
        ) { _ in }

        // No legacy host ever existed, yet the first successful save must
        // latch the one-time gate so a deliberate re-add is never rewritten.
        XCTAssertTrue(defaults.bool(forKey: HostConfigPersistence.cloudflareMigrationKey))
    }

    func testAcceptedExplicitPrimaryDoesNotRewriteSharedStateOnNextSnapshot() throws {
        let suite = "AcceptedPrimary.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = UserDefaultsSharedHostStore(defaults: defaults, legacyPlatform: .macOS)
        let host = HostConfig.defaultInternet
        let accepted = SharedHostStoreState(hosts: [host], primaryHostID: host.id)
        try store.save(accepted)
        let revision = store.revision()
        let persistence = HostConfigPersistence(defaults: defaults)
        persistence.commitAcceptedHostState(accepted, primaryIsExplicit: true)
        let snapshot = RuntimeSnapshot(
            hosts: [host], primaryHostID: host.id, primaryIsExplicit: true, healthByHost: [:], samplesByHost: [:]
        )
        _ = persistence.persist(snapshot) { _ in }
        XCTAssertEqual(store.revision(), revision)
        let restored = HostConfigPersistence(defaults: defaults).loadInitialConfiguration { _ in }
        XCTAssertEqual(restored.primaryIsExplicit, true)
    }

    func testForeignMethodCloudflareShapeSurvivesMigrationSaveAndRelaunch() throws {
        let legacy = HostConfig(
            displayName: "Cloudflare DNS", address: "1.1.1.1", method: .tcp, port: 443
        )
        var encoded = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(legacy)) as? [String: Any])
        encoded["method"] = "quic"
        let foreign = try JSONDecoder().decode(HostConfig.self, from: JSONSerialization.data(withJSONObject: encoded))
        XCTAssertFalse(foreign.hasSupportedMethod)
        XCTAssertFalse(HostConfigMigrator().requiresMigration([foreign]))
        XCTAssertEqual(HostConfigMigrator().migrate(foreign), foreign)

        for saveBeforeFirstLoad in [false, true] {
            let suite = "ForeignMethodMigration.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            defaults.set(true, forKey: "didSeedDefaultHosts")
            let store = UserDefaultsSharedHostStore(defaults: defaults, legacyPlatform: .macOS)
            try store.save(SharedHostStoreState(hosts: saveBeforeFirstLoad ? [] : [foreign], primaryHostID: foreign.id))
            let persistence = HostConfigPersistence(defaults: defaults)
            XCTAssertFalse(defaults.bool(forKey: HostConfigPersistence.cloudflareMigrationKey))
            if saveBeforeFirstLoad {
                let saved = persistence.persist(
                    RuntimeSnapshot(hosts: [foreign], primaryHostID: foreign.id, healthByHost: [:], samplesByHost: [:])
                ) { _ in }
                XCTAssertEqual(saved?.hosts, [foreign])
                XCTAssertTrue(defaults.bool(forKey: HostConfigPersistence.cloudflareMigrationKey))
            }

            let loaded = persistence.loadInitialConfiguration { _ in }
            XCTAssertEqual(loaded.hosts, [foreign], "an unsupported stored method must not be treated as legacy TCP")
            let saved = persistence.persist(
                RuntimeSnapshot(hosts: loaded.hosts, primaryHostID: loaded.primaryHostID, healthByHost: [:], samplesByHost: [:])
            ) { _ in }
            XCTAssertEqual(saved?.hosts, [foreign])
            XCTAssertTrue(defaults.bool(forKey: HostConfigPersistence.cloudflareMigrationKey))
            let reloaded = HostConfigPersistence(defaults: defaults).loadInitialConfiguration { _ in }
            XCTAssertEqual(reloaded.hosts, [foreign])
            let stored = try XCTUnwrap(store.load().state?.hosts.first)
            let roundTrip = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(stored)) as? [String: Any])
            XCTAssertEqual(roundTrip["method"] as? String, "quic")
        }
    }

    func testLegacyCloudflareHostMigratesOnceAndReAddedTCPStaysTCP() throws {
        let suiteName = "HostConfigPersistenceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let legacy = HostConfig(
            id: UUID(),
            displayName: "Cloudflare DNS",
            address: "1.1.1.1",
            method: .tcp,
            port: 443
        )
        try UserDefaultsSharedHostStore(defaults: defaults, legacyPlatform: .macOS).save(
            SharedHostStoreState(hosts: [legacy], primaryHostID: legacy.id)
        )
        let persistence = HostConfigPersistence(defaults: defaults)

        let loaded = persistence.loadInitialConfiguration { _ in }
        XCTAssertEqual(loaded.hosts.first?.method, .https, "legacy TCP host must migrate on load")
        persistence.persist(
            RuntimeSnapshot(
                hosts: loaded.hosts,
                primaryHostID: loaded.primaryHostID,
                healthByHost: [:],
                samplesByHost: [:]
            )
        ) { _ in }
        XCTAssertTrue(defaults.bool(forKey: HostConfigPersistence.cloudflareMigrationKey))

        // A legacy-shaped host deliberately saved after the latch (as if
        // re-added by hand) keeps its TCP configuration: the gate is one-time.
        let readded = [HostConfig(
            id: UUID(),
            displayName: "Cloudflare DNS",
            address: "1.1.1.1",
            method: .tcp,
            port: 443
        )]
        try UserDefaultsSharedHostStore(defaults: defaults, legacyPlatform: .macOS).save(
            SharedHostStoreState(hosts: readded, primaryHostID: readded[0].id)
        )
        let secondPersistence = HostConfigPersistence(defaults: defaults)
        let reloaded = secondPersistence.loadInitialConfiguration { _ in }
        XCTAssertEqual(reloaded.hosts.first?.method, .tcp)
    }

    func testKnownAutomaticSelectionDoesNotBecomeExplicitAfterPreferenceChanges() async throws {
        let gateway = HostConfig.defaultGatewayHost(address: "192.168.42.1")
        let internet = HostConfig(displayName: "Internet", address: "example.org")
        let store = HostStore(defaultHosts: [internet, gateway], primaryHostID: gateway.id, primaryIsExplicit: false)
        await store.delete(internet.id)
        await store.upsert(internet)
        let primary = await store.primaryHostID()
        XCTAssertEqual(primary, internet.id)
    }

    func testExplicitGatewayMatchingAutomaticChoiceSurvivesRelaunch() async throws {
        let suite = "PrimaryIntent.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let gateway = HostConfig.defaultGatewayHost(address: "192.168.42.1")
        let internet = HostConfig(displayName: "Internet", address: "example.org")
        try UserDefaultsSharedHostStore(defaults: defaults, legacyPlatform: .macOS)
            .save(SharedHostStoreState(hosts: [gateway], primaryHostID: gateway.id))
        let persistence = HostConfigPersistence(defaults: defaults)
        let store = persistence.loadInitialConfiguration { _ in }.makeHostStore()
        let runtime = PingRuntime(hostStore: store, scheduler: MeasurementScheduler(probeFactory: DefaultProbeFactory()))
        for explicit in [false, true, false] {
            if explicit { await store.selectPrimaryHost(gateway.id) }
            else { await store.reset(defaultHosts: [gateway]) }
            let snapshot = await runtime.currentSnapshot()
            XCTAssertNotNil(persistence.persist(snapshot) { _ in })
            let relaunched = HostConfigPersistence(defaults: defaults).loadInitialConfiguration { _ in }.makeHostStore()
            await relaunched.upsert(internet)
            let primary = await relaunched.primaryHostID()
            XCTAssertEqual(primary, explicit ? gateway.id : internet.id)
        }
    }

    func testPersistedDefaultGatewayPrimaryMovesToInternetHostOnce() throws {
        let suiteName = "HostConfigPersistenceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let gateway = HostConfig.defaultGatewayHost(address: "192.168.42.1")
        let internet = HostConfig(id: UUID(), displayName: "Quad9", address: "9.9.9.9")
        let hosts = [gateway, internet]
        try UserDefaultsSharedHostStore(defaults: defaults, legacyPlatform: .macOS).save(SharedHostStoreState(hosts: hosts, primaryHostID: gateway.id))

        let firstPersistence = HostConfigPersistence(defaults: defaults)
        let first = firstPersistence.loadInitialConfiguration { _ in }
        XCTAssertEqual(first.primaryHostID, internet.id)
        XCTAssertFalse(defaults.bool(forKey: HostConfigPersistence.movedPrimaryOffGatewayKey))
        firstPersistence.persist(
            RuntimeSnapshot(hosts: first.hosts, primaryHostID: first.primaryHostID, healthByHost: [:], samplesByHost: [:])
        ) { _ in }
        XCTAssertTrue(defaults.bool(forKey: HostConfigPersistence.movedPrimaryOffGatewayKey))

        // A user who picks the router afterwards keeps it.
        try UserDefaultsSharedHostStore(defaults: defaults, legacyPlatform: .macOS).save(SharedHostStoreState(hosts: hosts, primaryHostID: gateway.id))
        let second = HostConfigPersistence(defaults: defaults).loadInitialConfiguration { _ in }
        XCTAssertEqual(second.primaryHostID, gateway.id)
    }

    func testSavingRestoredRouterPrimaryDoesNotCompleteMigration() throws {
        let suiteName = "HostConfigPersistenceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let gateway = HostConfig.defaultGatewayHost(address: "192.168.42.1")
        let internet = HostConfig(id: UUID(), displayName: "Quad9", address: "9.9.9.9")
        try UserDefaultsSharedHostStore(defaults: defaults, legacyPlatform: .macOS)
            .save(SharedHostStoreState(hosts: [gateway, internet], primaryHostID: gateway.id))
        let persistence = HostConfigPersistence(defaults: defaults)
        let loaded = persistence.loadInitialConfiguration { _ in }
        XCTAssertEqual(loaded.primaryHostID, internet.id)

        // A cloud reconcile put the router back before the first save.
        persistence.persist(
            RuntimeSnapshot(hosts: loaded.hosts, primaryHostID: gateway.id, healthByHost: [:], samplesByHost: [:])
        ) { _ in }

        XCTAssertFalse(defaults.bool(forKey: HostConfigPersistence.movedPrimaryOffGatewayKey))
        let next = HostConfigPersistence(defaults: defaults).loadInitialConfiguration { _ in }
        XCTAssertEqual(next.primaryHostID, internet.id)
    }

    func testUnsavedPrimaryMoveIsRetriedOnNextLaunch() throws {
        let suiteName = "HostConfigPersistenceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let gateway = HostConfig.defaultGatewayHost(address: "192.168.42.1")
        let internet = HostConfig(id: UUID(), displayName: "Quad9", address: "9.9.9.9")
        try UserDefaultsSharedHostStore(defaults: defaults, legacyPlatform: .macOS)
            .save(SharedHostStoreState(hosts: [gateway, internet], primaryHostID: gateway.id))

        _ = HostConfigPersistence(defaults: defaults).loadInitialConfiguration { _ in }
        let retried = HostConfigPersistence(defaults: defaults).loadInitialConfiguration { _ in }

        XCTAssertEqual(retried.primaryHostID, internet.id)
    }

    func testLegacyDefaultHostsGainGoogleDNSOnce() throws {
        let suiteName = "HostConfigPersistenceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let legacyHosts = [
            HostConfig(displayName: "Cloudflare DNS", address: "1.1.1.1", method: .https, port: 443),
            HostConfig.defaultGatewayHost(address: "192.168.42.1")
        ]
        try defaults.setHostConfigs(legacyHosts)

        let loaded = HostConfigPersistence(defaults: defaults).loadInitialConfiguration { _ in }

        XCTAssertEqual(loaded.hosts.map(\.displayName), ["Cloudflare DNS", "Google DNS", "Default Gateway"])
        XCTAssertTrue(defaults.bool(forKey: "didSeedDefaultHosts"))
    }

    func testUserManagedHostsDoNotGainGoogleDNS() throws {
        let suiteName = "HostConfigPersistenceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let hosts = [
            HostConfig(displayName: "Cloudflare DNS", address: "1.1.1.1", method: .https, port: 443),
            HostConfig(displayName: "Router", address: "192.168.42.1", tier: .localGateway),
            HostConfig(displayName: "Office VPN", address: "10.0.0.8", tier: .remoteService)
        ]
        try defaults.setHostConfigs(hosts)

        let loaded = HostConfigPersistence(defaults: defaults).loadInitialConfiguration { _ in }

        XCTAssertEqual(loaded.hosts.map(\.displayName), ["Cloudflare DNS", "Router", "Office VPN"])
        XCTAssertFalse(loaded.hosts.contains { $0.displayName == "Google DNS" })
        XCTAssertTrue(defaults.bool(forKey: "didSeedDefaultHosts"))
    }

    func testDeletedDefaultHostIsNotReseededOnSubsequentLoad() throws {
        let suiteName = "HostConfigPersistenceTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let persistence = HostConfigPersistence(defaults: defaults)

        let initial = persistence.loadInitialConfiguration { _ in }

        XCTAssertEqual(initial.hosts.map(\.displayName), ["Cloudflare DNS", "Google DNS", "Default Gateway"])
        XCTAssertNotNil(defaults.data(forKey: "hostConfigs"))

        let editedHosts = initial.hosts.filter { $0.displayName != "Google DNS" }
        try defaults.setHostConfigs(editedHosts)
        defaults.primaryHostID = editedHosts.first?.id

        let reloaded = HostConfigPersistence(defaults: defaults).loadInitialConfiguration { _ in }

        XCTAssertEqual(reloaded.hosts.map(\.displayName), ["Cloudflare DNS", "Default Gateway"])
        XCTAssertFalse(reloaded.hosts.contains { $0.displayName == "Google DNS" })
    }

    @MainActor
    func testAddDefaultGatewayIsDraftOnlyAndDoesNotClobberAnOpenDraft() async throws {
        let detected = HostConfig(
            id: UUID(),
            displayName: "Detected Router",
            address: "192.168.12.254",
            method: .icmp,
            port: nil
        )
        let suite = "HostConfigPersistenceTests.\(UUID().uuidString)"
        let savedAllowsLocalProbes = UITestingEnvironment.defaults.allowsLocalNetworkProbes
        UITestingEnvironment.defaults.allowsLocalNetworkProbes = false
        defer {
            UITestingEnvironment.defaults.allowsLocalNetworkProbes = savedAllowsLocalProbes
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        }
        let model = PingScopeModel(
            cloudSyncDefaultsSuiteName: suite,
            gatewayDetectionOverride: { detected },
            gatewayResolutionOverride: { _ in detected }
        )
        let initialHosts = model.snapshot.hosts
        let initialAllowsLocalProbes = model.allowsLocalNetworkProbes
        XCTAssertFalse(initialAllowsLocalProbes)

        model.addDefaultGatewayHost()
        for _ in 0..<200 where model.gatewayDetectionText?.contains("review and save the host") != true {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(model.gatewayDetectionText?.contains("review and save the host") == true)
        XCTAssertEqual(model.snapshot.hosts, initialHosts, "Add Gateway must not upsert before Save")
        XCTAssertEqual(
            model.allowsLocalNetworkProbes,
            initialAllowsLocalProbes,
            "showing the draft must not enable local-network probing before Save"
        )
        XCTAssertNil(model.editingHostID, "a detected but unconfigured gateway must open as a new-host draft")
        XCTAssertTrue(model.isCreatingHost)
        XCTAssertEqual(model.draftHostID, detected.id)

        // Cancel truly cancels: Save is what adds the host.
        model.clearDraftHost()
        XCTAssertEqual(model.snapshot.hosts, initialHosts)
        XCTAssertEqual(model.allowsLocalNetworkProbes, initialAllowsLocalProbes)
        XCTAssertNil(model.editingHostID)

        model.addDefaultGatewayHost()
        for _ in 0..<200 where model.gatewayDetectionText?.contains("review and save the host") != true {
            try await Task.sleep(for: .milliseconds(5))
        }
        model.addDraftHost()
        XCTAssertTrue(model.snapshot.hosts.contains { $0.id == detected.id })
        XCTAssertTrue(model.allowsLocalNetworkProbes, "saving the gateway draft enables local probes")

        // An unrelated open draft is never clobbered.
        let blockedModel = PingScopeModel(
            cloudSyncDefaultsSuiteName: suite,
            gatewayDetectionOverride: { detected },
            gatewayResolutionOverride: { _ in detected }
        )
        let blockedInitialHosts = blockedModel.snapshot.hosts
        blockedModel.beginAddingHost()
        blockedModel.draftHostName = "Draft In Progress"
        blockedModel.draftHostAddress = "draft.example"

        blockedModel.addDefaultGatewayHost()
        for _ in 0..<200 where blockedModel.gatewayDetectionText?.contains("save or cancel the open editor first") != true {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(blockedModel.gatewayDetectionText?.contains("save or cancel the open editor first") == true)
        XCTAssertTrue(blockedModel.isCreatingHost)
        XCTAssertEqual(blockedModel.draftHostName, "Draft In Progress")
        XCTAssertEqual(blockedModel.draftHostAddress, "draft.example")
        XCTAssertNil(blockedModel.editingHostID)
        XCTAssertEqual(blockedModel.snapshot.hosts, blockedInitialHosts)
    }

    @MainActor
    func testResetToDefaultsClosesOpenExistingHostDraftButKeepsNewHostDraft() async throws {
        let suite = "HostConfigPersistenceTests.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let model = PingScopeModel(cloudSyncDefaultsSuiteName: suite)
        let existing = try XCTUnwrap(model.snapshot.hosts.first)
        model.loadDraft(from: existing)
        model.draftHostName = "Unsaved Existing Edit"
        XCTAssertEqual(model.editingHostID, existing.id)

        model.resetToDefaults()
        await model.waitForHostMutationCommits()
        XCTAssertNil(model.editingHostID, "reset must close a draft editing a host it removes/replaces")
        XCTAssertFalse(model.isCreatingHost)
        XCTAssertEqual(model.draftHostName, "")

        model.beginAddingHost()
        model.draftHostName = "Unsaved New Host"
        model.draftHostAddress = "new.example"
        model.resetToDefaults()
        await model.waitForHostMutationCommits()
        XCTAssertTrue(model.isCreatingHost, "reset must keep an unsaved new-host draft")
        XCTAssertNil(model.editingHostID)
        XCTAssertEqual(model.draftHostName, "Unsaved New Host")
        XCTAssertEqual(model.draftHostAddress, "new.example")
    }

    @MainActor
    func testAddDefaultGatewayForExistingHostOpensAsEdit() async throws {
        let suite = "HostConfigPersistenceTests.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let detectedBox = DetectedGatewayBox()
        let model = PingScopeModel(
            cloudSyncDefaultsSuiteName: suite,
            gatewayDetectionOverride: { detectedBox.host },
            gatewayResolutionOverride: { _ in detectedBox.host }
        )
        // A new network can change the router's address and probe method.
        // The app-managed gateway must keep its ID instead of editing a DNS host.
        let existing = try XCTUnwrap(model.snapshot.hosts.first(where: \.isManagedDefaultGateway))
        detectedBox.host = HostConfig(
            id: UUID(),
            displayName: "Default Gateway",
            address: "192.168.45.1",
            method: .icmp
        )

        model.addDefaultGatewayHost()
        for _ in 0..<200 where model.gatewayDetectionText?.contains("review and save the host") != true {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(model.editingHostID, existing.id)
        XCTAssertFalse(model.isCreatingHost)
        XCTAssertEqual(model.draftHostID, existing.id)
        XCTAssertEqual(model.draftHostAddress, "192.168.45.1")
        XCTAssertEqual(model.draftMethod, .icmp)
    }

    @MainActor
    func testMacDraftEditPreservesForeignMethodAndAbsentPort() throws {
        let host = HostConfig(id: UUID(), displayName: "Future", address: "future.example", method: .tcp, port: 443)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(host)) as? [String: Any])
        object["method"] = "quic"
        object["tier"] = "satellite"
        object["notifications"] = "digest"
        object.removeValue(forKey: "port")
        let foreign = try JSONDecoder().decode(
            HostConfig.self,
            from: JSONSerialization.data(withJSONObject: object)
        )
        let suite = "HostConfigPersistenceTests.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        let model = PingScopeModel(cloudSyncDefaultsSuiteName: suite)

        model.loadDraft(from: foreign)
        model.draftHostName = "Renamed Future Host"
        model.addDraftHost()

        let saved = try XCTUnwrap(model.snapshot.hosts.first { $0.id == foreign.id })
        XCTAssertEqual(saved.displayName, "Renamed Future Host")
        XCTAssertEqual(saved.preservedForeignMethodRawValue, "quic")
        XCTAssertEqual(saved.preservedForeignTierRawValue, "satellite")
        XCTAssertEqual(saved.preservedForeignNotificationsRawValue, "digest")
        XCTAssertNil(saved.port)
        let encoded = try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(saved)) as? [String: Any]
        )
        XCTAssertEqual(encoded["method"] as? String, "quic")
        XCTAssertEqual(encoded["tier"] as? String, "satellite")
        XCTAssertEqual(encoded["notifications"] as? String, "digest")

        model.loadDraft(from: saved)
        XCTAssertEqual(model.draftNotificationPolicy, .inherit)
        XCTAssertEqual(model.draftNetworkTier, nil)
        model.applyDraftNotificationPolicy(.inherit)
        XCTAssertNil(
            model.draftPreservedForeignNotificationsRawValue,
            "selecting the fallback Inherit value must clear a preserved foreign policy"
        )
        XCTAssertEqual(
            model.draftPreservedForeignTierRawValue,
            "satellite",
            "unrelated tier preservation must remain"
        )
        model.applyDraftNetworkTier(nil)
        XCTAssertNil(
            model.draftPreservedForeignTierRawValue,
            "selecting the fallback Auto value must clear a preserved foreign tier"
        )
        model.applyDraftMethod(.udp)
        XCTAssertNil(model.draftHost.preservedForeignMethodRawValue)
    }

    @MainActor
    func testMacHostDraftSavesCustomAndAutomaticColorWithoutChangingProbeConfiguration() throws {
        let customColor = HostDisplayColor(red: 0.15, green: 0.45, blue: 0.75)
        let host = HostConfig(
            id: UUID(),
            displayName: "Edge",
            address: "edge.example",
            tier: .remoteService,
            method: .tcp,
            port: 8443,
            interval: .milliseconds(1_250),
            timeout: .milliseconds(2_750),
            thresholds: LatencyThresholds(degradedMilliseconds: 240, downAfterFailures: 4),
            isEnabled: false,
            notifications: .muted,
            displayColor: nil
        )
        let model = PingScopeModel()

        model.loadDraft(from: host)
        model.draftDisplayColor = customColor
        model.addDraftHost()

        let saved = try XCTUnwrap(model.snapshot.hosts.first { $0.id == host.id })
        XCTAssertEqual(saved.displayColor, customColor)
        XCTAssertEqual(saved.displayName, host.displayName)
        XCTAssertEqual(saved.address, host.address)
        XCTAssertEqual(saved.tier, host.tier)
        XCTAssertEqual(saved.method, host.method)
        XCTAssertEqual(saved.port, host.port)
        XCTAssertEqual(saved.interval, host.interval)
        XCTAssertEqual(saved.timeout, host.timeout)
        XCTAssertEqual(saved.thresholds, host.thresholds)
        XCTAssertEqual(saved.isEnabled, host.isEnabled)
        XCTAssertEqual(saved.notifications, host.notifications)

        model.loadDraft(from: saved)
        XCTAssertEqual(model.draftDisplayColor, customColor)
        model.draftDisplayColor = nil
        model.addDraftHost()

        let automatic = try XCTUnwrap(model.snapshot.hosts.first { $0.id == host.id })
        XCTAssertNil(automatic.displayColor)
        XCTAssertEqual(automatic.address, host.address)
        XCTAssertEqual(automatic.method, host.method)
        XCTAssertEqual(automatic.port, host.port)
        XCTAssertEqual(automatic.interval, host.interval)
        XCTAssertEqual(automatic.timeout, host.timeout)
    }

    @MainActor
    func testMacHostDraftTreatsInvalidDecodableColorsAsAutomaticAndClearsThemOnSave() throws {
        for invalidColor in [
            HostDisplayColor(red: -0.1, green: 0.4, blue: 0.8),
            HostDisplayColor(red: .nan, green: 0.4, blue: 0.8),
        ] {
            let host = HostConfig(id: UUID(), displayName: "Invalid", address: "invalid.example", displayColor: invalidColor)
            let model = PingScopeModel()

            model.loadDraft(from: host)

            XCTAssertNil(model.draftDisplayColor)
            model.addDraftHost()
            XCTAssertNil(try XCTUnwrap(model.snapshot.hosts.first { $0.id == host.id }).displayColor)
        }
    }

    @MainActor
    func testMacModelColorSavePreservesRuntimeGenerationAndSamplesButProbeEditRestarts() async throws {
        let host = HostConfig.defaultInternet
        let tracker = MacProbeCancellationTracker()
        let runtime = PingRuntime(
            hostStore: HostStore(defaultHosts: [host]),
            scheduler: MeasurementScheduler(probeFactory: MacCancellationTrackingProbeFactory(tracker: tracker))
        )
        let model = PingScopeModel(runtimeForTesting: runtime)
        await runtime.start()
        try await tracker.waitUntilMeasurementStarts()
        let sample = PingResult.success(hostID: host.id, latency: .milliseconds(12))
        await runtime.ingest(sample)

        model.loadDraft(from: host)
        model.draftDisplayColor = HostDisplayColor(red: 0.2, green: 0.4, blue: 0.8)
        model.addDraftHost()
        try await waitUntilRuntimeHost(runtime, hostID: host.id) { $0.displayColor != nil }

        var snapshot = try await currentSnapshot(runtime)
        let cancellationCount = await tracker.cancellations()
        XCTAssertEqual(cancellationCount, 0)
        XCTAssertEqual(snapshot.samplesByHost[host.id]?.samples, [sample])

        let recolored = try XCTUnwrap(snapshot.hosts.first { $0.id == host.id })
        model.loadDraft(from: recolored)
        model.draftTimeoutMilliseconds = 3_000
        model.addDraftHost()
        try await tracker.waitForCancellations(atLeast: 1)

        snapshot = try await currentSnapshot(runtime)
        XCTAssertEqual(snapshot.primaryHost?.timeout, .milliseconds(3_000))
        await runtime.stop()
    }

    @MainActor
    func testMacModelReconcilesAcceptedRemoteColorThroughRuntimePresentationAndWidgetState() async throws {
        let suite = "MacAcceptedRemoteColor.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let host = HostConfig(id: UUID(), displayName: "Edge", address: "edge.example")
        let sharedStore = UserDefaultsSharedHostStore(defaults: defaults, legacyPlatform: .macOS)
        try sharedStore.save(SharedHostStoreState(hosts: [host], primaryHostID: host.id))
        let tracker = MacProbeCancellationTracker()
        let runtime = PingRuntime(
            hostStore: HostStore(defaultHosts: [host], primaryHostID: host.id),
            scheduler: MeasurementScheduler(probeFactory: MacCancellationTrackingProbeFactory(tracker: tracker))
        )
        let model = PingScopeModel(cloudSyncDefaultsSuiteName: suite, runtimeOverride: runtime)
        model.overlayShowsAllHosts = true
        let retainedSample = PingResult.success(
            hostID: host.id,
            latency: .milliseconds(21),
            timestamp: Date()
        )
        await runtime.ingest(retainedSample)
        await runtime.start()
        try await tracker.waitUntilMeasurementStarts()
        var remote = host
        remote.displayColor = HostDisplayColor(red: 0.18, green: 0.46, blue: 0.79)
        let acceptedState = SharedHostStoreState(hosts: [remote], primaryHostID: host.id)
        try sharedStore.save(acceptedState)

        await model.reconcileAcceptedCloudHostState(acceptedState)

        XCTAssertEqual(model.snapshot.primaryHost, remote)
        XCTAssertEqual(model.snapshot.primarySeries?.samples, [retainedSample])
        let widgetSnapshot = WidgetSnapshot.make(from: model.snapshot)
        XCTAssertEqual(
            widgetSnapshot.hosts.first?.displayColor,
            WidgetHostDisplayColor(resolvedColor: ResolvedHostDisplayColor(hostID: host.id, displayColor: remote.displayColor))
        )
        try await Task.sleep(for: .milliseconds(250))
        let remoteColor = try XCTUnwrap(remote.displayColor)
        XCTAssertEqual(model.displayPresentation.allHostGraphSeries.first?.resolvedColor, .custom(remoteColor))
        let cancellationsAfterRemoteEdit = await tracker.cancellations()
        XCTAssertEqual(cancellationsAfterRemoteEdit, 0)

        model.loadDraft(from: try XCTUnwrap(model.snapshot.primaryHost))
        model.draftNotificationPolicy = .muted
        model.addDraftHost()
        try await waitUntilRuntimeHost(runtime, hostID: host.id) { $0.notifications == .muted }
        let afterLocalEdit = try await currentSnapshot(runtime)
        XCTAssertEqual(afterLocalEdit.primaryHost?.displayColor, remote.displayColor)
        XCTAssertEqual(afterLocalEdit.primarySeries?.samples, [retainedSample])
        let cancellationsAfterLocalEdit = await tracker.cancellations()
        XCTAssertEqual(cancellationsAfterLocalEdit, 0)
        await runtime.stop()
    }

    @MainActor
    func testMacBlockedAcceptedDeliveryKeepsRemoteColorAndConcurrentUnrelatedLocalEdit() async throws {
        let suite = "MacAcceptedDeliveryRace.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let host = HostConfig(id: UUID(), displayName: "Edge", address: "edge.example")
        let peer = HostConfig(id: UUID(), displayName: "Peer", address: "peer.example")
        let sharedStore = UserDefaultsSharedHostStore(defaults: defaults, legacyPlatform: .macOS)
        try sharedStore.save(SharedHostStoreState(hosts: [host, peer], primaryHostID: host.id))
        let localPersistence = HostConfigPersistence(defaults: defaults)
        _ = localPersistence.loadInitialConfiguration { _ in }
        let tracker = MacProbeCancellationTracker()
        let runtime = PingRuntime(
            hostStore: HostStore(defaultHosts: [host, peer], primaryHostID: host.id),
            scheduler: MeasurementScheduler(probeFactory: MacCancellationTrackingProbeFactory(tracker: tracker))
        )
        let model = PingScopeModel(cloudSyncDefaultsSuiteName: suite, runtimeOverride: runtime)
        let retainedSample = PingResult.success(
            hostID: host.id,
            latency: .milliseconds(21),
            timestamp: Date()
        )
        await runtime.ingest(retainedSample)
        await runtime.start()
        try await tracker.waitUntilMeasurementStarts()
        var remoteHost = host
        remoteHost.displayColor = HostDisplayColor(red: 0.18, green: 0.46, blue: 0.79)
        let capturedRemoteState = SharedHostStoreState(
            hosts: [remoteHost, peer],
            primaryHostID: host.id
        )
        try sharedStore.save(capturedRemoteState)
        let deliveryGate = MacAcceptedHostDeliveryGate()
        let delivery = Task { @MainActor in
            await deliveryGate.block()
            await model.reconcileAcceptedCloudHostState(capturedRemoteState)
        }
        await deliveryGate.waitUntilBlocked()

        var locallyEditedPeer = peer
        locallyEditedPeer.notifications = .muted
        localPersistence.persist(
            RuntimeSnapshot(
                hosts: [host, locallyEditedPeer],
                primaryHostID: host.id,
                healthByHost: [:],
                samplesByHost: [:]
            ),
            logger: { _ in }
        )
        await runtime.upsertHost(locallyEditedPeer)
        await deliveryGate.release()
        await delivery.value

        let snapshot = model.snapshot
        XCTAssertEqual(snapshot.hosts.first { $0.id == host.id }?.displayColor, remoteHost.displayColor)
        XCTAssertEqual(snapshot.hosts.first { $0.id == peer.id }?.notifications, .muted)
        XCTAssertEqual(snapshot.samplesByHost[host.id]?.samples, [retainedSample])
        let cancellationCount = await tracker.cancellations()
        XCTAssertEqual(cancellationCount, 0)
        await runtime.stop()
    }

    @MainActor
    func testMacLocalSaveAfterAcceptedResolutionCannotRollbackModelRuntimeStoreOrUploads() async throws {
        let suite = "MacAcceptedCommitRace.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let host = HostConfig(id: UUID(), displayName: "Edge", address: "edge.example")
        let peer = HostConfig(id: UUID(), displayName: "Peer", address: "peer.example")
        let sharedStore = UserDefaultsSharedHostStore(defaults: defaults, legacyPlatform: .macOS)
        try sharedStore.save(SharedHostStoreState(hosts: [host, peer], primaryHostID: host.id))
        let runtime = PingRuntime(
            hostStore: HostStore(defaultHosts: [host, peer], primaryHostID: host.id),
            scheduler: MeasurementScheduler(probeFactory: DefaultProbeFactory())
        )
        let retainedSample = PingResult.success(hostID: host.id, latency: .milliseconds(19))
        await runtime.ingest(retainedSample)
        let commitGate = MacAcceptedHostDeliveryGate()
        let uploadRecorder = MacHostUploadRecorder()
        let model = PingScopeModel(
            cloudSyncDefaultsSuiteName: suite,
            runtimeOverride: runtime,
            acceptedHostReconciliationGate: { await commitGate.block() },
            cloudHostUploadObserver: uploadRecorder.record
        )
        var remoteHost = host
        remoteHost.displayColor = HostDisplayColor(red: 0.18, green: 0.46, blue: 0.79)
        let capturedRemoteState = SharedHostStoreState(
            hosts: [remoteHost, peer],
            primaryHostID: host.id
        )
        try sharedStore.save(capturedRemoteState)

        let delivery = Task { @MainActor in
            await model.reconcileAcceptedCloudHostState(capturedRemoteState)
        }
        await commitGate.waitUntilBlocked()

        model.loadDraft(from: peer)
        model.draftNotificationPolicy = .muted
        model.addDraftHost()
        await commitGate.release()
        await delivery.value
        try await waitUntilRuntimeHost(runtime, hostID: peer.id) { $0.notifications == .muted }
        await model.waitForHostMutationCommits()

        var locallyEditedPeer = peer
        locallyEditedPeer.notifications = .muted
        let expectedHosts = [remoteHost, locallyEditedPeer]
        XCTAssertEqual(model.snapshot.hosts, expectedHosts)
        let runtimeSnapshot = try await currentSnapshot(runtime)
        XCTAssertEqual(runtimeSnapshot.hosts, expectedHosts)
        XCTAssertEqual(runtimeSnapshot.samplesByHost[host.id]?.samples, [retainedSample])
        XCTAssertEqual(sharedStore.load().state?.hosts, expectedHosts)
        XCTAssertEqual(uploadRecorder.values(), [expectedHosts])
    }

    @MainActor
    func testMacAcceptedDeliveryWaitsForIntervalMutationRuntimeStoreAndModelCommit() async throws {
        let suite = "MacAcceptedMutationBarrier.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let host = HostConfig(id: UUID(), displayName: "Edge", address: "edge.example")
        let peer = HostConfig(id: UUID(), displayName: "Peer", address: "peer.example")
        let sharedStore = UserDefaultsSharedHostStore(defaults: defaults, legacyPlatform: .macOS)
        try sharedStore.save(SharedHostStoreState(hosts: [host, peer], primaryHostID: host.id))
        let runtimeCommitGate = MacBlockedProbeCancellationGate()
        let runtime = PingRuntime(
            hostStore: HostStore(defaultHosts: [host, peer], primaryHostID: host.id),
            scheduler: MeasurementScheduler(
                probeFactory: MacBlockedCancellationProbeFactory(gate: runtimeCommitGate)
            )
        )
        let acceptedCommitGate = MacAcceptedHostDeliveryGate()
        let uploadRecorder = MacHostUploadRecorder()
        let model = PingScopeModel(
            cloudSyncDefaultsSuiteName: suite,
            runtimeOverride: runtime,
            acceptedHostReconciliationGate: { await acceptedCommitGate.block() },
            cloudHostUploadObserver: uploadRecorder.record
        )
        await runtime.start()
        try await runtimeCommitGate.waitUntilMeasurementStarts()
        let retainedSample = PingResult.success(hostID: host.id, latency: .milliseconds(23))
        await runtime.ingest(retainedSample)

        var remotelyEditedPeer = peer
        remotelyEditedPeer.displayColor = HostDisplayColor(red: 0.18, green: 0.46, blue: 0.79)
        let capturedRemoteState = SharedHostStoreState(
            hosts: [host, remotelyEditedPeer],
            primaryHostID: host.id
        )
        try sharedStore.save(capturedRemoteState)

        model.setPingInterval(.seconds(3), for: host.id)
        try await runtimeCommitGate.waitUntilCancellationStarts()
        let delivery = Task { @MainActor in
            await model.reconcileAcceptedCloudHostState(capturedRemoteState)
        }
        for _ in 0..<50 where !(await acceptedCommitGate.blocked()) {
            try await Task.sleep(for: .milliseconds(1))
        }
        let acceptedEnteredBeforeLocalCommit = await acceptedCommitGate.blocked()

        await runtimeCommitGate.release()
        await acceptedCommitGate.waitUntilBlocked()
        await acceptedCommitGate.release()
        await delivery.value

        var locallyEditedHost = host
        locallyEditedHost.interval = .seconds(3)
        let expectedHosts = [locallyEditedHost, remotelyEditedPeer]
        let runtimeSnapshot = try await currentSnapshot(runtime)
        XCTAssertFalse(acceptedEnteredBeforeLocalCommit)
        XCTAssertEqual(model.snapshot.hosts, expectedHosts)
        XCTAssertEqual(model.snapshot.samplesByHost[host.id]?.samples, [retainedSample])
        XCTAssertEqual(runtimeSnapshot.hosts, expectedHosts)
        XCTAssertEqual(runtimeSnapshot.samplesByHost[host.id]?.samples, [retainedSample])
        XCTAssertEqual(sharedStore.load().state?.hosts, expectedHosts)
        XCTAssertEqual(uploadRecorder.values(), [expectedHosts])
        await runtime.stop()
    }

    func testMacSharedHostStoreSameHostLaterLocalEditWinsWholeHostConflict() throws {
        let suite = "MacAcceptedDeliverySameHost.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let host = HostConfig(id: UUID(), displayName: "Edge", address: "edge.example")
        let sharedStore = UserDefaultsSharedHostStore(defaults: defaults, legacyPlatform: .macOS)
        try sharedStore.save(SharedHostStoreState(hosts: [host], primaryHostID: host.id))
        let persistence = HostConfigPersistence(defaults: defaults)
        _ = persistence.loadInitialConfiguration { _ in }
        var remote = host
        remote.displayColor = HostDisplayColor(red: 0.18, green: 0.46, blue: 0.79)
        try sharedStore.save(SharedHostStoreState(hosts: [remote], primaryHostID: host.id))
        var laterLocal = host
        laterLocal.displayName = "Locally Renamed"
        laterLocal.notifications = .muted

        persistence.persist(
            RuntimeSnapshot(
                hosts: [laterLocal],
                primaryHostID: host.id,
                healthByHost: [:],
                samplesByHost: [:]
            ),
            logger: { _ in }
        )

        XCTAssertEqual(sharedStore.load().state?.hosts, [laterLocal])
    }
}

private func currentSnapshot(_ runtime: PingRuntime) async throws -> RuntimeSnapshot {
    let stream = await runtime.snapshots()
    var iterator = stream.makeAsyncIterator()
    guard let snapshot = await iterator.next() else { throw MacRuntimeTestTimeout() }
    return snapshot
}

@MainActor
private func waitUntilRuntimeHost(
    _ runtime: PingRuntime,
    hostID: UUID,
    matches: (HostConfig) -> Bool
) async throws {
    for _ in 0..<100 {
        let snapshot = try await currentSnapshot(runtime)
        if let host = snapshot.hosts.first(where: { $0.id == hostID }), matches(host) { return }
        try await Task.sleep(for: .milliseconds(10))
    }
    throw MacRuntimeTestTimeout()
}

private final class DetectedGatewayBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: HostConfig?

    var host: HostConfig? {
        get { lock.withLock { value } }
        set { lock.withLock { value = newValue } }
    }
}

private struct MacRuntimeTestTimeout: Error {}

private actor MacAcceptedHostDeliveryGate {
    private var isBlocked = false
    private var isReleased = false
    private var blockedWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func block() async {
        isBlocked = true
        blockedWaiters.forEach { $0.resume() }
        blockedWaiters.removeAll()
        while !isReleased {
            await withCheckedContinuation { releaseWaiters.append($0) }
        }
    }

    func waitUntilBlocked() async {
        while !isBlocked {
            await withCheckedContinuation { blockedWaiters.append($0) }
        }
    }

    func release() {
        isReleased = true
        releaseWaiters.forEach { $0.resume() }
        releaseWaiters.removeAll()
    }

    func blocked() -> Bool {
        isBlocked
    }
}

private final class MacHostUploadRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var uploads: [[HostConfig]] = []

    func record(_ hosts: [HostConfig]) {
        lock.withLock { uploads.append(hosts) }
    }

    func values() -> [[HostConfig]] {
        lock.withLock { uploads }
    }
}

private actor MacProbeCancellationTracker {
    private var started = false
    private var cancellationCount = 0

    func markStarted() { started = true }
    func markCancelled() { cancellationCount += 1 }
    func cancellations() -> Int { cancellationCount }

    func waitUntilMeasurementStarts() async throws {
        for _ in 0..<100 where !started { try await Task.sleep(for: .milliseconds(10)) }
        if !started { throw MacRuntimeTestTimeout() }
    }

    func waitForCancellations(atLeast count: Int) async throws {
        for _ in 0..<100 where cancellationCount < count { try await Task.sleep(for: .milliseconds(10)) }
        if cancellationCount < count { throw MacRuntimeTestTimeout() }
    }
}

private struct MacCancellationTrackingProbeFactory: ProbeFactory {
    let tracker: MacProbeCancellationTracker
    func makeProbe(for method: PingMethod) async -> any PingProbe { MacCancellationTrackingProbe(tracker: tracker) }
}

private struct MacCancellationTrackingProbe: PingProbe {
    let tracker: MacProbeCancellationTracker
    func measure(_ host: HostConfig) async -> PingResult {
        await tracker.markStarted()
        return await withTaskCancellationHandler {
            try? await Task.sleep(for: .seconds(60))
            return .failure(hostID: host.id, reason: .timeout)
        } onCancel: {
            Task { await tracker.markCancelled() }
        }
    }
}

private actor MacBlockedProbeCancellationGate {
    private var measurementStarted = false
    private var cancellationStarted = false
    private var isReleased = false
    private var measurementWaiters: [CheckedContinuation<Void, Never>] = []
    private var cancellationWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func markMeasurementStarted() {
        measurementStarted = true
        measurementWaiters.forEach { $0.resume() }
        measurementWaiters.removeAll()
    }

    func markCancellationStarted() {
        cancellationStarted = true
        cancellationWaiters.forEach { $0.resume() }
        cancellationWaiters.removeAll()
    }

    func waitUntilMeasurementStarts() async throws {
        while !measurementStarted {
            await withCheckedContinuation { measurementWaiters.append($0) }
        }
    }

    func waitUntilCancellationStarts() async throws {
        while !cancellationStarted {
            await withCheckedContinuation { cancellationWaiters.append($0) }
        }
    }

    func waitForRelease() async {
        while !isReleased {
            await withCheckedContinuation { releaseWaiters.append($0) }
        }
    }

    func release() {
        isReleased = true
        releaseWaiters.forEach { $0.resume() }
        releaseWaiters.removeAll()
    }
}

private struct MacBlockedCancellationProbeFactory: ProbeFactory {
    let gate: MacBlockedProbeCancellationGate

    func makeProbe(for method: PingMethod) async -> any PingProbe {
        MacBlockedCancellationProbe(gate: gate)
    }
}

private struct MacBlockedCancellationProbe: PingProbe {
    let gate: MacBlockedProbeCancellationGate

    func measure(_ host: HostConfig) async -> PingResult {
        await gate.markMeasurementStarted()
        return await withTaskCancellationHandler {
            await gate.waitForRelease()
            try? await Task.sleep(for: .seconds(60))
            return .failure(hostID: host.id, reason: .timeout)
        } onCancel: {
            Task { await gate.markCancellationStarted() }
        }
    }
}
