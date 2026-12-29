import PingScopeCore
import XCTest
@testable import PingScopeCloudSync

/// The registry's supersede rules decide whether a local host edit ever
/// reaches iCloud, so they are pinned directly rather than through the
/// service's upload path.
final class CloudSyncHostVersionRegistryTests: XCTestCase {
    func testCorruptConfigDoesNotDiscardAValidPeerOnRestart() async throws {
        let suite = "PartialConfig.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let peer = localHost()
        let invalid = UUID()
        let original = CloudSyncHostVersionRegistry(suiteName: suite)
        await original.recordConfirmed([CloudSyncHostVersion(config: peer, modifiedAt: Date())])
        let key = "PingScope.CloudSync.HostConfig"
        let data = try XCTUnwrap(defaults.data(forKey: key))
        var configs = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        configs[invalid.uuidString] = "unreadable host"
        defaults.set(try JSONSerialization.data(withJSONObject: configs), forKey: key)

        let restored = CloudSyncHostVersionRegistry(suiteName: suite)
        let confirmed = await restored.config(for: peer.id)
        let invalidConfig = await restored.config(for: invalid)
        XCTAssertEqual(confirmed, peer)
        XCTAssertNil(invalidConfig)
    }

    func testRestoredHostAtCapacityCannotAcknowledgeAnOverflowingRemoteAddition() async throws {
        try await withRegistry { registry in
            let suite = "RemoteCapacity.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { defaults.removePersistentDomain(forName: suite) }
            let store = UserDefaultsSharedHostStore(defaults: defaults, legacyPlatform: .macOS)
            let hosts = (0..<64).map { HostConfig(displayName: "Host \($0)", address: "host\($0).example") }
            let restored = hosts[63]
            let baseline = SharedHostStoreState(hosts: hosts, primaryHostID: restored.id, selectedHostID: restored.id)
            try store.save(baseline)
            let receipt = CloudSyncHostSnapshotOrder()
            let extra = HostConfig(displayName: "Peer", address: "peer.example")
            let proposal = SharedHostStoreState(hosts: Array(hosts.dropLast()) + [extra])

            // While the receipt waits, delete and restore the same configuration.
            // The host list is equal to the baseline again, so no rebase is needed.
            let deletion = await registry.markPendingDeletion(restored.id)
            await registry.confirmDeletion(restored.id, snapshotOrder: deletion)
            await registry.reserveHostEdits([restored], modifiedAt: Date())
            let committed = try await registry.commitRemoteHostState(
                proposal, replacing: baseline,
                versions: [CloudSyncHostVersion(config: extra, modifiedAt: Date())],
                confirmingDeletions: [restored.id], capturedOrder: receipt, hostStore: store
            )
            let extraVersion = await registry.config(for: extra.id)
            XCTAssertNil(committed, "the local restoration leaves no room for another host")
            XCTAssertNil(extraVersion, "a host absent from storage cannot be confirmed")
            XCTAssertEqual(store.load().state, baseline)
        }
    }

    func testRemoteCommitRechecksLocalEditsReservedAfterConflictResolution() async throws {
        for offset in [-1, 0, 1] {
            try await withRegistry { registry in
                let suite = "RemoteCommit.\(UUID().uuidString)"
                let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
                defer { defaults.removePersistentDomain(forName: suite) }
                let store = UserDefaultsSharedHostStore(defaults: defaults, legacyPlatform: .macOS)
                let original = localHost()
                var local = original
                local.displayName = "Local edit"
                var peer = original
                peer.displayName = "Peer edit"
                let sibling = HostConfig(displayName: "Sibling", address: "8.8.8.8")
                let baseline = SharedHostStoreState(hosts: [original])
                try store.save(baseline)
                let time = Date()
                await registry.recordConfirmed([CloudSyncHostVersion(config: original, modifiedAt: time.addingTimeInterval(-10))])
                let receipt = CloudSyncHostSnapshotOrder()
                let remote = CloudSyncHostVersion(config: peer, modifiedAt: time)
                let before = await registry.conflictVersion(for: original)
                XCTAssertEqual(CloudSyncConflictResolver.resolve(local: before, remote: remote), remote)

                // The receiver can suspend for sample deletions after that decision.
                let editedAt = time.addingTimeInterval(Double(offset))
                try store.save(SharedHostStoreState(hosts: [local]))
                await registry.reserveHostEdits([local], modifiedAt: editedAt)
                let queued = await registry.changedVersions(for: [local], modifiedAt: editedAt)
                XCTAssertEqual(queued.count, 1)
                _ = try await registry.commitRemoteHostState(
                    SharedHostStoreState(hosts: [peer, sibling]), replacing: baseline,
                    versions: [remote, CloudSyncHostVersion(config: sibling, modifiedAt: time)],
                    confirmingDeletions: [], capturedOrder: receipt, hostStore: store
                )
                let pending = await registry.filterStillCurrent(queued)
                let confirmed = await registry.config(for: original.id)
                XCTAssertEqual(store.load().state?.hosts, [offset >= 0 ? local : peer, sibling])
                XCTAssertEqual(pending, offset >= 0 ? queued : [])
                XCTAssertEqual(confirmed, offset >= 0 ? original : peer)
            }
        }
    }

    func testRestorationCoalescesUUIDAliasesAndKeepsValidPeerMetadata() async throws {
        let suite = "HostAliases.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let id = try XCTUnwrap(UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE"))
        let key = id.uuidString
        let alias = key.lowercased()
        let host = HostConfig(id: id, displayName: "Canonical", address: "service.example")
        var older = host
        older.displayName = "Alias"
        let other = UUID()
        defaults.set([key: 200.0, alias: 100.0, other.uuidString: "invalid"] as [String: Any],
                     forKey: "PingScope.CloudSync.HostModifiedAt")
        defaults.set([key: 300.0, alias: 250.0], forKey: "PingScope.CloudSync.HostQueuedModifiedAt")
        defaults.set([alias: 250.0], forKey: "PingScope.CloudSync.HostRetiredQueuedModifiedAt")
        defaults.set(try JSONEncoder().encode([key: host, alias: older, other.uuidString: host]),
                     forKey: "PingScope.CloudSync.HostConfig")
        let registry = CloudSyncHostVersionRegistry(suiteName: suite)
        let confirmed = await registry.modifiedAt(for: id)
        let reserved = await registry.conflictModifiedAt(for: id)
        let restored = await registry.config(for: id)
        let mismatched = await registry.config(for: other)
        XCTAssertEqual(confirmed, Date(timeIntervalSince1970: 200))
        XCTAssertEqual(reserved, Date(timeIntervalSince1970: 300))
        XCTAssertEqual(restored, host)
        XCTAssertNil(mismatched)
    }

    func testDeletionMarkRetiresOnlyAKnownPreDeletionReservationAcrossRestart() async throws {
        for ownership in ["older", "equal", "newer", "unordered"] {
            let suiteName = "DeletionMarkFloorOwnership.\(UUID().uuidString)"
            defer { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }
            let registry = CloudSyncHostVersionRegistry(suiteName: suiteName)
            let host = localHost("Accepted original")
            let now = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
            let floor = now.addingTimeInterval(3_600)
            await registry.recordIfNotSuperseded([CloudSyncHostVersion(config: host, modifiedAt: now)])
            var edit = host
            edit.displayName = "Unacknowledged reservation"
            let earlyOrder = CloudSyncHostSnapshotOrder()
            let reservationOrder = CloudSyncHostSnapshotOrder()
            let lateOrder = CloudSyncHostSnapshotOrder()
            let deletionOrder = ownership == "newer" ? earlyOrder : ownership == "equal" ? reservationOrder : lateOrder
            if ownership == "unordered" {
                // The wire floor alone provides no durable proof whether an
                // unacknowledged upload preceded deletion or restored the host.
                _ = await registry.changedVersions(for: [edit], modifiedAt: floor, snapshotOrder: reservationOrder)
            } else {
                await registry.reserveHostEdits([edit], modifiedAt: floor, snapshotOrder: reservationOrder)
            }
            await registry.markPendingDeletion(host.id, snapshotOrder: deletionOrder)
            let shouldRetire = ownership == "older" || ownership == "equal"
            let markedFloor = await registry.conflictModifiedAt(for: host.id)
            XCTAssertEqual(markedFloor, shouldRetire ? now : floor,
                           "mark D must persist only proven pre-D floor retirement: \(ownership)")
            let pending = await registry.pendingDeletions()
            XCTAssertEqual(pending, [host.id], "retirement must not acknowledge the deletion")

            let restarted = CloudSyncHostVersionRegistry(suiteName: suiteName)
            let orders = await restarted.pendingDeletionOrders()
            await restarted.confirmDeletion(host.id, snapshotOrder: try XCTUnwrap(orders[host.id]))
            let confirmedFloor = await restarted.conflictModifiedAt(for: host.id)
            XCTAssertEqual(confirmedFloor, shouldRetire ? nil : floor,
                           "restart must preserve newer and unordered intent without reviving retired intent: \(ownership)")
            let again = CloudSyncHostVersionRegistry(suiteName: suiteName)
            let persistedFloor = await again.conflictModifiedAt(for: host.id)
            XCTAssertEqual(persistedFloor, shouldRetire ? nil : floor)
        }
    }
    func testConfirmedDeletionRetiresConflictProtectionAcrossRegistryRecreation() async throws {
        for remoteDeletion in [false, true] {
            let suiteName = "CloudSyncHostVersionRegistryTests.\(UUID().uuidString)"
            defer { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }
            let registry = CloudSyncHostVersionRegistry(suiteName: suiteName)
            let host = localHost("Deleted incarnation")
            let now = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
            let oldFloor = now.addingTimeInterval(3_600)
            let originalOrder = CloudSyncHostSnapshotOrder()
            await registry.reserveHostEdits([host], modifiedAt: oldFloor, snapshotOrder: originalOrder)
            let originalVersions = await registry.changedVersions(for: [host], modifiedAt: oldFloor, snapshotOrder: originalOrder)
            let originalVersion = try XCTUnwrap(originalVersions.first)
            await registry.recordIfNotSuperseded(originalVersions)

            if remoteDeletion {
                await registry.applyBatch([], confirmingDeletions: [host.id])
            } else {
                let deletionOrder = CloudSyncHostSnapshotOrder()
                await registry.markPendingDeletion(host.id, snapshotOrder: deletionOrder)
                await registry.confirmDeletion(host.id, snapshotOrder: deletionOrder)
            }
            let deletedFloor = await registry.conflictModifiedAt(for: host.id)
            XCTAssertNil(deletedFloor, "confirmed deletion retires conflict protection for its old incarnation")
            let staleVersions = await registry.filterStillCurrent([originalVersion])
            XCTAssertTrue(staleVersions.isEmpty, "retiring the conflict floor must not revive an old upload")

            let recreated = CloudSyncHostVersionRegistry(suiteName: suiteName)
            let restoredFloor = await recreated.conflictModifiedAt(for: host.id)
            XCTAssertNil(restoredFloor, "retirement must survive service recreation")
            var peer = host
            peer.displayName = "Peer recreation"
            let peerDate = now.addingTimeInterval(10)
            await recreated.applyBatch([CloudSyncHostVersion(config: peer, modifiedAt: peerDate)], confirmingDeletions: [])
            let peerFloor = await recreated.conflictModifiedAt(for: host.id)
            XCTAssertEqual(peerFloor, peerDate, "the deleted incarnation must not outrank a recreated peer host")
            let initial = await recreated.initialVersions(for: [peer], capturedAt: now.addingTimeInterval(20))
            XCTAssertEqual(initial.map(\.modifiedAt), [peerDate], "recovery must reuse the accepted peer version")

            var localEdit = peer
            localEdit.displayName = "Fresh local intent after clock rollback"
            let editOrder = CloudSyncHostSnapshotOrder()
            await recreated.reserveHostEdits([localEdit], modifiedAt: now.addingTimeInterval(-120), snapshotOrder: editOrder)
            let editedVersions = await recreated.changedVersions(for: [localEdit], modifiedAt: now, snapshotOrder: editOrder)
            let edited = try XCTUnwrap(editedVersions.first)
            XCTAssertGreaterThan(edited.modifiedAt, oldFloor, "fresh local versions still outrank the retained mint history")
            let activeFloor = await recreated.conflictModifiedAt(for: host.id)
            XCTAssertEqual(activeFloor, edited.modifiedAt, "fresh local intent reactivates conflict protection")
            let restarted = CloudSyncHostVersionRegistry(suiteName: suiteName)
            let restartedFloor = await restarted.conflictModifiedAt(for: host.id)
            XCTAssertEqual(try XCTUnwrap(restartedFloor).timeIntervalSince1970, edited.modifiedAt.timeIntervalSince1970, accuracy: 0.000_001)
        }
    }

    func testConfirmedLocalDeletionPreservesNewerRestoreConflictFloor() async throws {
        let suiteName = "CloudSyncHostVersionRegistryTests.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }
        let registry = CloudSyncHostVersionRegistry(suiteName: suiteName)
        let original = localHost("Before deletion")
        let now = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
        await registry.recordIfNotSuperseded([CloudSyncHostVersion(config: original, modifiedAt: now)])
        let deletionOrder = CloudSyncHostSnapshotOrder()
        await registry.markPendingDeletion(original.id, snapshotOrder: deletionOrder)
        var restored = original
        restored.displayName = "Reserved restoration"
        let restoreOrder = CloudSyncHostSnapshotOrder()
        let restoreDate = now.addingTimeInterval(3_600)
        await registry.reserveHostEdits([restored], modifiedAt: restoreDate, snapshotOrder: restoreOrder)
        let waiting = await registry.changedVersions(for: [restored], modifiedAt: restoreDate, snapshotOrder: restoreOrder)
        XCTAssertTrue(waiting.isEmpty, "a restore cannot overtake the pending deletion")

        await registry.confirmDeletion(original.id, snapshotOrder: deletionOrder)

        let conflictFloor = await registry.conflictModifiedAt(for: original.id)
        XCTAssertEqual(conflictFloor, restoreDate, "D1 cannot retire a newer unconfirmed R1")
        let restoredVersions = await registry.changedVersions(for: [restored], modifiedAt: now, snapshotOrder: restoreOrder)
        XCTAssertEqual(restoredVersions.map(\.config), [restored])
        XCTAssertEqual(restoredVersions.map(\.snapshotOrder), [restoreOrder])
        let restarted = CloudSyncHostVersionRegistry(suiteName: suiteName)
        let restartedFloor = await restarted.conflictModifiedAt(for: original.id)
        XCTAssertEqual(restartedFloor, restoreDate, "the pending restoration remains protected after restart")
        await registry.confirmDeletion(original.id, snapshotOrder: deletionOrder)
        let afterDuplicateConfirmation = await registry.conflictModifiedAt(for: original.id)
        XCTAssertEqual(afterDuplicateConfirmation, restoreDate)
    }

    func testDeletionConfirmationAfterRestartRetiresOnlyAcknowledgedConflictFloor() async throws {
        for reserveRestoration in [false, true] {
            let suiteName = "CloudSyncHostVersionRegistryTests.\(UUID().uuidString)"
            defer { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }
            let registry = CloudSyncHostVersionRegistry(suiteName: suiteName)
            let original = localHost("Before pending deletion")
            let now = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
            let originalDate = now.addingTimeInterval(3_600)
            let originalOrder = CloudSyncHostSnapshotOrder()
            await registry.reserveHostEdits([original], modifiedAt: originalDate, snapshotOrder: originalOrder)
            let originalVersions = await registry.changedVersions(for: [original], modifiedAt: originalDate, snapshotOrder: originalOrder)
            await registry.recordIfNotSuperseded(originalVersions)
            await registry.markPendingDeletion(original.id)
            var restored = original
            restored.displayName = "Unconfirmed restoration across restart"
            let restoreDate = now.addingTimeInterval(7_200)
            if reserveRestoration {
                await registry.reserveHostEdits([restored], modifiedAt: restoreDate)
            }

            // Restart retains D1 and R1's timestamp but loses R1's process-local
            // reservation identity. Startup drains D1 before uploading R1.
            let restarted = CloudSyncHostVersionRegistry(suiteName: suiteName)
            let pendingOrders = await restarted.pendingDeletionOrders()
            let restoredDeletionOrder = try XCTUnwrap(pendingOrders[original.id])
            await restarted.confirmDeletion(original.id, snapshotOrder: restoredDeletionOrder)
            let conflictFloor = await restarted.conflictModifiedAt(for: original.id)
            XCTAssertEqual(conflictFloor, reserveRestoration ? restoreDate : nil,
                           "only an acknowledged floor can retire when restart lost the reservation's ordering")
            let pending = await restarted.pendingDeletions()
            XCTAssertTrue(pending.isEmpty)
            let accepted = await restarted.modifiedAt(for: original.id)
            XCTAssertNil(accepted, "preserving a reservation does not acknowledge it")

            let afterConfirmationRestart = CloudSyncHostVersionRegistry(suiteName: suiteName)
            let persistedFloor = await afterConfirmationRestart.conflictModifiedAt(for: original.id)
            XCTAssertEqual(persistedFloor, reserveRestoration ? restoreDate : nil)
            if reserveRestoration {
                let recovery = await afterConfirmationRestart.initialVersions(
                    for: [restored], capturedAt: now.addingTimeInterval(-120), now: now.addingTimeInterval(-120)
                )
                let recovered = try XCTUnwrap(recovery.first)
                XCTAssertEqual(recovered.config, restored)
                XCTAssertGreaterThan(recovered.modifiedAt, restoreDate,
                                     "startup recovery still remints above the retained floor after clock rollback")
            }
        }
    }

    func testRetiredConflictFloorDoesNotHideNewerLegacyQueuedVersion() async throws {
        let suiteName = "CloudSyncHostVersionRegistryTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let registry = CloudSyncHostVersionRegistry(suiteName: suiteName)
        let host = localHost()
        let oldFloor = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down)).addingTimeInterval(3_600)
        await registry.reserveHostEdits([host], modifiedAt: oldFloor)
        await registry.confirmDeletion(host.id)

        // An older app knows only the existing queued-floor key. Its new
        // reservation must not inherit retirement metadata left by this app.
        let newerFloor = oldFloor.addingTimeInterval(1)
        defaults.set([host.id.uuidString: newerFloor.timeIntervalSince1970], forKey: "PingScope.CloudSync.HostQueuedModifiedAt")
        let restarted = CloudSyncHostVersionRegistry(suiteName: suiteName)
        let conflictFloor = await restarted.conflictModifiedAt(for: host.id)
        XCTAssertEqual(conflictFloor, newerFloor)
    }

    func testIdenticalPendingReservationKeepsItsOriginalVersionWhenAnotherHostChanges() async throws {
        try await withRegistry { registry in
            let original = localHost("Original A")
            let other = localHost("Original B")
            let acceptedAt = Date()
            await registry.recordIfNotSuperseded([
                CloudSyncHostVersion(config: original, modifiedAt: acceptedAt),
                CloudSyncHostVersion(config: other, modifiedAt: acceptedAt)
            ])
            var edit = original
            edit.displayName = "Pending A"
            var otherEdit = other
            otherEdit.displayName = "Changed B"
            let firstOrder = CloudSyncHostSnapshotOrder()
            let firstTime = acceptedAt.addingTimeInterval(10)
            await registry.reserveHostEdits([edit], modifiedAt: firstTime, snapshotOrder: firstOrder)
            let firstVersions = await registry.changedVersions(for: [edit], modifiedAt: firstTime, snapshotOrder: firstOrder)
            let first = try XCTUnwrap(firstVersions.first)

            // The Mac persistence path reserves complete queued snapshots.
            // Including pending A while editing B is a retry, not another A edit.
            let secondOrder = CloudSyncHostSnapshotOrder()
            await registry.reserveHostEdits(
                [edit, otherEdit], modifiedAt: acceptedAt.addingTimeInterval(30), snapshotOrder: secondOrder
            )
            let afterOtherEdit = await registry.changedVersions(for: [edit], modifiedAt: Date())
            XCTAssertEqual(afterOtherEdit, [first], "unchanged A retains its timestamp, queue time and order")
            let stillCurrent = await registry.filterStillCurrent([first])
            XCTAssertEqual(stillCurrent, [first], "an unrelated B edit must not retire A's already queued send")
            let acknowledged = await registry.config(for: original.id)
            XCTAssertEqual(acknowledged, original, "idempotent reservation is not upload acknowledgement")
            let otherVersions = await registry.changedVersions(for: [otherEdit], modifiedAt: Date())
            XCTAssertEqual(otherVersions.map(\.config), [otherEdit])

            await registry.reserveHostEdits([edit], modifiedAt: acceptedAt.addingTimeInterval(40))
            let repeated = await registry.changedVersions(for: [edit], modifiedAt: Date())
            XCTAssertEqual(repeated, [first], "an explicit retry of the same current intent also keeps its version")
            await registry.recordIfNotSuperseded([first])
            let finalConfig = await registry.config(for: original.id)
            let finalTimestamp = await registry.modifiedAt(for: original.id)
            XCTAssertEqual(finalConfig, edit)
            XCTAssertEqual(finalTimestamp, first.modifiedAt)
        }
    }

    func testIdenticalRecreationReservationPreservesD1OrderButRemintsAfterD2OrRemoteAcceptance() async throws {
        try await withRegistry { registry in
            let host = localHost()
            let now = Date()
            await registry.recordIfNotSuperseded([CloudSyncHostVersion(config: host, modifiedAt: now)])
            let firstDeletion = CloudSyncHostSnapshotOrder()
            await registry.markPendingDeletion(host.id, snapshotOrder: firstDeletion)
            let firstRestore = CloudSyncHostSnapshotOrder()
            await registry.reserveHostEdits([host], modifiedAt: now.addingTimeInterval(10), snapshotOrder: firstRestore)
            let firstFloorValue = await registry.conflictModifiedAt(for: host.id)
            let firstFloor = try XCTUnwrap(firstFloorValue)
            await registry.reserveHostEdits([host], modifiedAt: now.addingTimeInterval(20))
            let repeatedFloor = await registry.conflictModifiedAt(for: host.id)
            XCTAssertEqual(repeatedFloor, firstFloor, "retrying R1 behind D1 must retain its first reservation")
            await registry.confirmDeletion(host.id, snapshotOrder: firstDeletion)
            let restoredVersions = await registry.changedVersions(for: [host], modifiedAt: Date())
            let restored = try XCTUnwrap(restoredVersions.first)
            XCTAssertEqual(restored.snapshotOrder, firstRestore)
            XCTAssertEqual(restored.modifiedAt, firstFloor)

            let secondDeletion = CloudSyncHostSnapshotOrder()
            await registry.markPendingDeletion(host.id, snapshotOrder: secondDeletion)
            let secondRestore = CloudSyncHostSnapshotOrder()
            await registry.reserveHostEdits([host], modifiedAt: now, snapshotOrder: secondRestore)
            await registry.confirmDeletion(host.id, snapshotOrder: secondDeletion)
            let recreatedVersions = await registry.changedVersions(for: [host], modifiedAt: Date())
            let recreated = try XCTUnwrap(recreatedVersions.first)
            XCTAssertEqual(recreated.snapshotOrder, secondRestore, "R2 is a new intent even with identical configuration")
            XCTAssertGreaterThan(recreated.modifiedAt, restored.modifiedAt)
            let staleRestore = await registry.filterStillCurrent([restored])
            XCTAssertTrue(staleRestore.isEmpty)

            var peer = host
            peer.displayName = "Newer accepted peer"
            let peerTime = recreated.modifiedAt.addingTimeInterval(1)
            await registry.applyBatch([CloudSyncHostVersion(config: peer, modifiedAt: peerTime)], confirmingDeletions: [])
            await registry.reserveHostEdits([host], modifiedAt: now.addingTimeInterval(60), snapshotOrder: secondRestore)
            let staleAfterPeer = await registry.changedVersions(for: [host], modifiedAt: Date(), snapshotOrder: secondRestore)
            XCTAssertTrue(staleAfterPeer.isEmpty, "a repeated pre-peer snapshot cannot overwrite its newer acceptance")
            let accepted = await registry.config(for: host.id)
            XCTAssertEqual(accepted, peer)
            let freshOrder = CloudSyncHostSnapshotOrder()
            await registry.reserveHostEdits([host], modifiedAt: now, snapshotOrder: freshOrder)
            let freshVersions = await registry.changedVersions(for: [host], modifiedAt: Date(), snapshotOrder: freshOrder)
            let fresh = try XCTUnwrap(freshVersions.first)
            XCTAssertGreaterThan(fresh.modifiedAt, peerTime, "a genuinely later explicit reversion must mint above the peer")
            XCTAssertEqual(fresh.snapshotOrder, freshOrder)
        }
    }

    func testAcceptedRemoteHostRetiresOlderPendingDeletionButReservationDoesNot() async throws {
        try await withRegistry { registry in
            let host = localHost()
            let deletionOrder = CloudSyncHostSnapshotOrder()
            await registry.markPendingDeletion(host.id, snapshotOrder: deletionOrder)
            let restoreOrder = CloudSyncHostSnapshotOrder()
            await registry.reserveHostEdits([host], modifiedAt: Date(), snapshotOrder: restoreOrder)
            let beforeRemote = await registry.pendingDeletions(matching: [host.id: deletionOrder])
            XCTAssertEqual(beforeRemote, [host.id], "a local restore reservation still waits for its earlier D1 wire deletion")

            var remote = host
            remote.displayName = "Accepted remote edit"
            await registry.applyBatch([CloudSyncHostVersion(config: remote, modifiedAt: Date())], confirmingDeletions: [])

            let pendingAfterAcceptance = await registry.pendingDeletions()
            let staleWireIDs = await registry.pendingDeletions(matching: [host.id: deletionOrder])
            XCTAssertTrue(pendingAfterAcceptance.isEmpty, "accepted remote state retires the older tombstone")
            XCTAssertTrue(staleWireIDs.isEmpty)
            await registry.markPendingDeletion(host.id, snapshotOrder: deletionOrder)
            let afterStaleRemark = await registry.pendingDeletions()
            XCTAssertTrue(afterStaleRemark.isEmpty, "a stale local task cannot recreate a deletion older than remote acceptance")
            let config = await registry.config(for: host.id)
            XCTAssertEqual(config, remote)

            let nextDeletionOrder = CloudSyncHostSnapshotOrder()
            await registry.markPendingDeletion(host.id, snapshotOrder: nextDeletionOrder)
            let newWireIDs = await registry.pendingDeletions(matching: [host.id: nextDeletionOrder])
            XCTAssertEqual(newWireIDs, [host.id], "a fresh D2 after remote acceptance remains eligible")
        }
    }

    func testOlderDeletionCannotReplaceOrConfirmNewerPendingDeletion() async throws {
        try await withRegistry { registry in
            let host = localHost()
            let firstDeletionOrder = CloudSyncHostSnapshotOrder()
            await registry.markPendingDeletion(host.id, snapshotOrder: firstDeletionOrder)
            let firstRestoreOrder = CloudSyncHostSnapshotOrder()
            await registry.reserveHostEdits([host], modifiedAt: Date(), snapshotOrder: firstRestoreOrder)
            let secondDeletionOrder = CloudSyncHostSnapshotOrder()
            await registry.markPendingDeletion(host.id, snapshotOrder: secondDeletionOrder)

            let resumedFirstOrder = await registry.markPendingDeletion(host.id, snapshotOrder: firstDeletionOrder)
            XCTAssertEqual(resumedFirstOrder, firstDeletionOrder, "a queued send retains its own deletion identity")
            await registry.confirmDeletion(host.id, snapshotOrder: resumedFirstOrder)
            let pending = await registry.pendingDeletionOrders()
            XCTAssertEqual(pending, [host.id: secondDeletionOrder], "D1 cannot retire the newer D2 tombstone")

            await registry.confirmDeletion(host.id, snapshotOrder: secondDeletionOrder)
            let staleRestore = await registry.changedVersions(for: [host], modifiedAt: Date(), snapshotOrder: firstRestoreOrder)
            XCTAssertTrue(staleRestore.isEmpty, "D2 supersedes the restore captured between D1 and D2")
            let laterRestoreOrder = CloudSyncHostSnapshotOrder()
            await registry.reserveHostEdits([host], modifiedAt: Date(), snapshotOrder: laterRestoreOrder)
            let laterRestore = await registry.changedVersions(for: [host], modifiedAt: Date(), snapshotOrder: laterRestoreOrder)
            XCTAssertEqual(laterRestore.map(\.config), [host])
            await registry.recordIfNotSuperseded(laterRestore)
            await registry.confirmDeletion(host.id, snapshotOrder: firstDeletionOrder)
            await registry.confirmDeletion(host.id, snapshotOrder: secondDeletionOrder)
            let restoredConfig = await registry.config(for: host.id)
            XCTAssertEqual(restoredConfig, host, "duplicate old acknowledgements cannot clear the later acknowledged restore")
        }
    }

    func testLateDeletionConfirmationPreservesNewerRemoteAcceptance() async throws {
        try await withRegistry { registry in
            let local = localHost()
            let deletionOrder = CloudSyncHostSnapshotOrder()
            await registry.markPendingDeletion(local.id, snapshotOrder: deletionOrder)
            let restoreOrder = CloudSyncHostSnapshotOrder()
            await registry.reserveHostEdits([local], modifiedAt: Date(), snapshotOrder: restoreOrder)
            var remote = local
            remote.displayName = "Newer remote acceptance"
            let remoteModifiedAt = Date().addingTimeInterval(10)
            await registry.applyBatch([CloudSyncHostVersion(config: remote, modifiedAt: remoteModifiedAt)], confirmingDeletions: [])

            await registry.confirmDeletion(local.id, snapshotOrder: deletionOrder)

            let pending = await registry.pendingDeletions()
            let config = await registry.config(for: local.id)
            let modifiedAt = await registry.modifiedAt(for: local.id)
            XCTAssertTrue(pending.isEmpty)
            XCTAssertEqual(config, remote)
            XCTAssertEqual(modifiedAt, remoteModifiedAt)
            let staleRestore = await registry.changedVersions(for: [local], modifiedAt: Date(), snapshotOrder: restoreOrder)
            XCTAssertTrue(staleRestore.isEmpty, "a late deletion acknowledgement cannot move the remote cutoff backward")
            let laterOrder = CloudSyncHostSnapshotOrder()
            await registry.reserveHostEdits([local], modifiedAt: Date(), snapshotOrder: laterOrder)
            let laterEdit = await registry.changedVersions(for: [local], modifiedAt: Date(), snapshotOrder: laterOrder)
            XCTAssertEqual(laterEdit.map(\.config), [local])
        }
    }

    func testRestoreReservationAfterPendingDeletionSurvivesConfirmation() async throws {
        try await withRegistry { registry in
            let restored = localHost()
            var previous = restored
            previous.displayName = "Before deletion"
            let previousOrder = CloudSyncHostSnapshotOrder()
            await registry.reserveHostEdits([previous], modifiedAt: Date(), snapshotOrder: previousOrder)
            let previousVersions = await registry.changedVersions(for: [previous], modifiedAt: Date(), snapshotOrder: previousOrder)
            await registry.recordIfNotSuperseded(previousVersions)
            await registry.markPendingDeletion(restored.id)
            let restoreOrder = CloudSyncHostSnapshotOrder()
            await registry.reserveHostEdits([restored], modifiedAt: Date(), snapshotOrder: restoreOrder)
            let beforeConfirmation = await registry.changedVersions(for: [restored], modifiedAt: Date(), snapshotOrder: restoreOrder)
            XCTAssertTrue(beforeConfirmation.isEmpty, "a later reservation must not send ahead of its tombstone")
            await registry.confirmDeletion(restored.id)
            let restoredVersions = await registry.changedVersions(for: [restored], modifiedAt: Date(), snapshotOrder: restoreOrder)
            XCTAssertEqual(restoredVersions.map(\.config), [restored])
            let staleVersions = await registry.filterStillCurrent(previousVersions)
            XCTAssertTrue(staleVersions.isEmpty, "the deletion still supersedes older captured snapshots")
            var remote = restored
            remote.displayName = "Remote accepted after restore capture"
            await registry.applyBatch([CloudSyncHostVersion(config: remote, modifiedAt: Date().addingTimeInterval(10))], confirmingDeletions: [])
            let supersededRestore = await registry.changedVersions(for: [restored], modifiedAt: Date(), snapshotOrder: restoreOrder)
            XCTAssertTrue(supersededRestore.isEmpty, "an actual later remote acceptance still supersedes the queued restore")
        }
    }

    func testLaterLocalReservationSurvivesWallClockRollbackAfterRemoteAcceptance() async throws {
        try await withRegistry { registry in
            let remote = localHost()
            let wireDate = Date().addingTimeInterval(120)
            await registry.applyBatch(
                [CloudSyncHostVersion(config: remote, modifiedAt: wireDate)], confirmingDeletions: []
            )
            var local = remote
            local.displayName = "Edited after clock rollback"
            let rolledBackDate = Date().addingTimeInterval(-120)
            let snapshotOrder = CloudSyncHostSnapshotOrder()
            await registry.reserveHostEdits([local], modifiedAt: rolledBackDate, snapshotOrder: snapshotOrder)
            let candidates = await registry.changedVersions(
                for: [local], modifiedAt: rolledBackDate, snapshotOrder: snapshotOrder
            )
            let reserved = try XCTUnwrap(candidates.first, "a later edit must survive wall-clock rollback")
            XCTAssertGreaterThan(reserved.modifiedAt, wireDate)
            XCTAssertEqual(reserved.queuedAt, rolledBackDate, "reservation keeps the original wire-clock capture")
            XCTAssertEqual(reserved.snapshotOrder, snapshotOrder)
            let beforeAcknowledgement = await registry.config(for: local.id)
            XCTAssertEqual(beforeAcknowledgement, remote, "reservation alone does not acknowledge the edit")
            let sendable = await registry.filterStillCurrent(candidates)
            XCTAssertEqual(sendable, candidates)
            await registry.recordIfNotSuperseded(candidates)
            let afterAcknowledgement = await registry.config(for: local.id)
            XCTAssertEqual(afterAcknowledgement, local)

            await registry.confirmDeletion(local.id)
            let staleAfterDeletion = await registry.filterStillCurrent(candidates)
            XCTAssertTrue(staleAfterDeletion.isEmpty)
            let recreationOrder = CloudSyncHostSnapshotOrder()
            await registry.reserveHostEdits([local], modifiedAt: rolledBackDate, snapshotOrder: recreationOrder)
            let recreated = await registry.changedVersions(
                for: [local], modifiedAt: rolledBackDate, snapshotOrder: recreationOrder
            )
            XCTAssertGreaterThan(try XCTUnwrap(recreated.first).modifiedAt, reserved.modifiedAt)
        }
    }

    func testPreAcceptanceSnapshotStaysStaleDespiteFutureWallClockCapture() async throws {
        try await withRegistry { registry in
            let remote = localHost()
            var stale = remote
            stale.displayName = "Captured before remote acceptance"
            let staleOrder = CloudSyncHostSnapshotOrder()
            let staleDate = Date().addingTimeInterval(3_600)
            let staleCandidate = CloudSyncHostVersion(
                config: stale, modifiedAt: staleDate, queuedAt: staleDate, snapshotOrder: staleOrder
            )
            await registry.applyBatch(
                [CloudSyncHostVersion(config: remote, modifiedAt: Date())], confirmingDeletions: []
            )

            let queued = await registry.changedVersions(
                for: [stale], modifiedAt: staleDate, snapshotOrder: staleOrder
            )
            XCTAssertTrue(queued.isEmpty, "later task execution must not refresh an older snapshot's order")
            let initial = await registry.initialVersions(
                for: [stale], capturedAt: staleDate, snapshotOrder: staleOrder
            )
            XCTAssertTrue(initial.isEmpty)
            let sendable = await registry.filterStillCurrent([staleCandidate])
            XCTAssertTrue(sendable.isEmpty)
            await registry.recordIfNotSuperseded([staleCandidate])
            let accepted = await registry.config(for: remote.id)
            XCTAssertEqual(accepted, remote, "a stale acknowledgement cannot regress the accepted host")

            await registry.applyBatch(
                [CloudSyncHostVersion(config: remote, modifiedAt: Date())], confirmingDeletions: []
            )
            await registry.reserveHostEdits([stale], modifiedAt: staleDate, snapshotOrder: staleOrder)
            let reserved = await registry.changedVersions(
                for: [stale], modifiedAt: staleDate, snapshotOrder: staleOrder
            )
            XCTAssertTrue(reserved.isEmpty, "a delayed reservation must retain its earlier snapshot order")
        }
    }

    func testInitialSnapshotAfterRemoteAcceptanceSurvivesWallClockRollback() async throws {
        try await withRegistry { registry in
            let remote = localHost()
            let wireDate = Date().addingTimeInterval(120)
            await registry.applyBatch(
                [CloudSyncHostVersion(config: remote, modifiedAt: wireDate)], confirmingDeletions: []
            )
            let rolledBackDate = Date().addingTimeInterval(-120)
            let snapshotOrder = CloudSyncHostSnapshotOrder()
            let initial = await registry.initialVersions(
                for: [remote], capturedAt: rolledBackDate, snapshotOrder: snapshotOrder
            )
            let current = try XCTUnwrap(initial.first, "recovery must republish its current accepted host")
            XCTAssertEqual(current.modifiedAt, wireDate, "recovery must reuse the accepted wire version")
            XCTAssertEqual(current.queuedAt, rolledBackDate)
            XCTAssertEqual(current.snapshotOrder, snapshotOrder)
            let sendable = await registry.filterStillCurrent(initial)
            XCTAssertEqual(sendable, initial)

            var newer = remote
            newer.displayName = "Accepted while the initial upload waited"
            await registry.applyBatch(
                [CloudSyncHostVersion(config: newer, modifiedAt: wireDate.addingTimeInterval(1))],
                confirmingDeletions: []
            )
            let superseded = await registry.filterStillCurrent(initial)
            XCTAssertTrue(superseded.isEmpty)
            await registry.recordIfNotSuperseded(initial)
            let accepted = await registry.config(for: remote.id)
            XCTAssertEqual(accepted, newer)
        }
    }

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
            let queued = CloudSyncHostVersion(
                config: host, modifiedAt: Date().addingTimeInterval(-10), snapshotOrder: CloudSyncHostSnapshotOrder()
            )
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
            let snapshotOrder = CloudSyncHostSnapshotOrder()
            // Peer clock is two minutes ahead: its timestamp sits in our
            // future; the stale queued snapshot must still be rejected.
            await registry.applyBatch(
                [CloudSyncHostVersion(config: remote, modifiedAt: Date().addingTimeInterval(120))],
                confirmingDeletions: []
            )

            let queuedBeforeAcceptance = Date().addingTimeInterval(-10)
            let local = HostConfig(id: id, displayName: "Local DNS", address: "1.1.1.1")
            let versions = await registry.changedVersions(
                for: [local],
                modifiedAt: queuedBeforeAcceptance,
                snapshotOrder: snapshotOrder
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

    func testMixedClampedAndValidVersionsKeepTheEffectiveOrdering() {
        let host = localHost()
        // Once enough time passes, the rejected wire time fits the current
        // skew window. It must not regain priority over a later valid edit.
        let received = Date().addingTimeInterval(-25 * 3_600)
        let repaired = CloudSyncHostVersion(
            config: host,
            modifiedAt: received,
            originalModifiedAt: received.addingTimeInterval(48 * 3_600)
        )
        let valid = CloudSyncHostVersion(config: host, modifiedAt: received.addingTimeInterval(25 * 3_600))
        XCTAssertEqual(CloudSyncConflictResolver.resolve(local: repaired, remote: valid), valid)
        XCTAssertEqual(CloudSyncConflictResolver.resolve(local: valid, remote: repaired), valid)
        let older = CloudSyncHostVersion(config: host, modifiedAt: received.addingTimeInterval(-1))
        XCTAssertEqual(CloudSyncConflictResolver.resolve(local: repaired, remote: older), repaired)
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
            let storedRemoteValue = await registry.modifiedAt(for: id)
            let storedRemote = try XCTUnwrap(storedRemoteValue)
            XCTAssertGreaterThan(
                try XCTUnwrap(versions.first).modifiedAt,
                storedRemote,
                "the local edit must out-rank the retained peer version on other devices"
            )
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

    func testRecordIfNotSupersededAppliesTheSameAcceptTimeRule() async throws {
        try await withRegistry { registry in
            let id = UUID()
            let remote = HostConfig(id: id, displayName: "Remote DNS", address: "1.1.1.1")
            let host = HostConfig(id: id, displayName: "Local DNS", address: "1.1.1.1")
            let staleOrder = CloudSyncHostSnapshotOrder()
            await registry.applyBatch(
                [CloudSyncHostVersion(config: remote, modifiedAt: Date().addingTimeInterval(120))],
                confirmingDeletions: []
            )

            // Queued before acceptance: dropped, registry keeps the remote.
            await registry.recordIfNotSuperseded([
                CloudSyncHostVersion(
                    config: host, modifiedAt: Date().addingTimeInterval(-10), snapshotOrder: staleOrder
                )
            ])
            let afterStale = await registry.config(for: host.id)
            XCTAssertEqual(afterStale?.displayName, "Remote DNS")

            // Queued after acceptance: recorded over the remote version.
            await registry.recordIfNotSuperseded([
                CloudSyncHostVersion(
                    config: host, modifiedAt: Date().addingTimeInterval(5), snapshotOrder: CloudSyncHostSnapshotOrder()
                )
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

    func testNonFiniteStoredTimestampsDoNotBlockSaneHostVersions() async throws {
        for invalidTimestamp in [Double.nan, Double.infinity, -Double.infinity] {
            let suiteName = "CloudSyncNonFiniteHostVersion.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
            defer { defaults.removePersistentDomain(forName: suiteName) }
            let host = localHost()
            let unaffectedHost = localHost("Unaffected")
            let now = Date()
            let unaffectedTimestamp = now.addingTimeInterval(3_600)
            let seed = CloudSyncHostVersionRegistry(suiteName: suiteName)
            await seed.recordIfNotSuperseded([
                CloudSyncHostVersion(config: host, modifiedAt: now),
                CloudSyncHostVersion(config: unaffectedHost, modifiedAt: unaffectedTimestamp)
            ])
            let key = "PingScope.CloudSync.HostModifiedAt"
            defaults.set([
                host.id.uuidString: invalidTimestamp,
                unaffectedHost.id.uuidString: unaffectedTimestamp.timeIntervalSince1970
            ], forKey: key)
            let persisted = try XCTUnwrap(defaults.dictionary(forKey: key) as? [String: Double])
            XCTAssertFalse(try XCTUnwrap(persisted[host.id.uuidString]).isFinite, "the fixture must retain its invalid value")

            let registry = CloudSyncHostVersionRegistry(suiteName: suiteName)
            let restoredTimestamp = await registry.modifiedAt(for: host.id)
            let restoredConfig = await registry.config(for: host.id)
            let unaffected = await registry.modifiedAt(for: unaffectedHost.id)
            XCTAssertNil(restoredTimestamp, "nonfinite ordering metadata must be discarded")
            XCTAssertEqual(restoredConfig, host, "discarding a timestamp must retain the accepted configuration")
            XCTAssertEqual(
                try XCTUnwrap(unaffected).timeIntervalSince1970,
                unaffectedTimestamp.timeIntervalSince1970,
                accuracy: 0.000_001,
                "valid peer-clock ordering must survive reload"
            )

            var peer = host
            peer.displayName = "Sane peer edit"
            let peerVersion = CloudSyncHostVersion(config: peer, modifiedAt: now.addingTimeInterval(10))
            let conflictTimestamp = await registry.conflictModifiedAt(for: host.id)
            let localVersion = CloudSyncHostVersion(config: host, modifiedAt: conflictTimestamp ?? .distantPast)
            XCTAssertEqual(CloudSyncConflictResolver.resolve(local: localVersion, remote: peerVersion), peerVersion)

            let initialVersions = await registry.initialVersions(for: [host], capturedAt: now, now: now)
            let initial = try XCTUnwrap(initialVersions.first)
            XCTAssertTrue(initial.modifiedAt.timeIntervalSince1970.isFinite)
            XCTAssertEqual(initial.modifiedAt, now, "initial upload must replace the unusable stored timestamp")
            var edit = host
            edit.displayName = "Sane local edit"
            let changedVersions = await registry.changedVersions(for: [edit], modifiedAt: now.addingTimeInterval(1))
            let changed = try XCTUnwrap(changedVersions.first)
            XCTAssertTrue(changed.modifiedAt.timeIntervalSince1970.isFinite)
            XCTAssertGreaterThan(changed.modifiedAt, initial.modifiedAt)
            XCTAssertEqual(CloudSyncConflictResolver.resolve(local: changed, remote: peerVersion), peerVersion)

            await registry.applyBatch([peerVersion], confirmingDeletions: [])
            let reloaded = CloudSyncHostVersionRegistry(suiteName: suiteName)
            let acceptedConfig = await reloaded.config(for: host.id)
            let acceptedTimestamp = await reloaded.modifiedAt(for: host.id)
            XCTAssertEqual(acceptedConfig, peer)
            XCTAssertEqual(
                try XCTUnwrap(acceptedTimestamp).timeIntervalSince1970,
                peerVersion.modifiedAt.timeIntervalSince1970,
                accuracy: 0.000_001
            )
        }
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
            XCTAssertGreaterThan(try XCTUnwrap(stale.first).modifiedAt, Date().addingTimeInterval(900))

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
            XCTAssertGreaterThan(try XCTUnwrap(versions.first).modifiedAt, stored)
        }
    }

    func testInitialSnapshotCapturedBeforeRemoteAcceptanceSkipsStaleHost() async throws {
        try await withRegistry { registry in
            let id = UUID()
            let remote = HostConfig(id: id, displayName: "Remote DNS", address: "1.1.1.1")
            let local = HostConfig(id: id, displayName: "Local DNS", address: "1.1.1.1")
            let capturedAt = Date().addingTimeInterval(-1)
            let snapshotOrder = CloudSyncHostSnapshotOrder()
            await registry.applyBatch(
                [CloudSyncHostVersion(config: remote, modifiedAt: Date().addingTimeInterval(120))],
                confirmingDeletions: []
            )

            let initial = await registry.initialVersions(
                for: [local], capturedAt: capturedAt, snapshotOrder: snapshotOrder
            )
            XCTAssertTrue(initial.isEmpty, "a host snapshot older than the remote accept must not upload")
        }
    }

    func testFastClockRemoteTimestampIsClampedOnAccept() async throws {
        let suiteName = "CloudSyncHostVersionRegistryTests.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName) }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let registry = CloudSyncHostVersionRegistry(suiteName: suiteName)
        let remote = HostConfig(id: UUID(), displayName: "Remote DNS", address: "1.1.1.1")
        await registry.applyBatch(
            [CloudSyncHostVersion(config: remote, modifiedAt: Date().addingTimeInterval(CloudSyncHostVersionRegistry.maximumClockSkew + 60))],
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

    func testExplicitReservationsRejectOlderCapturesAndLateAcknowledgementsAfterClockRollback() async throws {
        try await withRegistry { registry in
            let original = localHost("Acknowledged")
            let acceptedAt = Date()
            await registry.recordIfNotSuperseded([
                CloudSyncHostVersion(config: original, modifiedAt: acceptedAt)
            ])
            var firstEdit = original
            firstEdit.displayName = "A"
            var latestEdit = original
            latestEdit.displayName = "B"
            let firstQueuedAt = acceptedAt.addingTimeInterval(3_600)
            let latestQueuedAt = acceptedAt.addingTimeInterval(-60)
            await registry.reserveHostEdits([firstEdit], modifiedAt: firstQueuedAt)
            let firstVersions = await registry.changedVersions(for: [firstEdit], modifiedAt: firstQueuedAt)
            let first = try XCTUnwrap(firstVersions.first)
            await registry.reserveHostEdits([latestEdit], modifiedAt: latestQueuedAt)
            let latestVersions = await registry.changedVersions(for: [latestEdit], modifiedAt: latestQueuedAt)
            let latest = try XCTUnwrap(latestVersions.first)

            XCTAssertGreaterThan(latest.modifiedAt, first.modifiedAt, "reservation order must survive clock rollback")
            XCTAssertEqual(latest.queuedAt, latestQueuedAt)
            let acknowledgedBeforeUpload = await registry.config(for: original.id)
            XCTAssertEqual(acknowledgedBeforeUpload, original)
            let staleCaptures = await registry.changedVersions(for: [firstEdit], modifiedAt: firstQueuedAt)
            XCTAssertTrue(staleCaptures.isEmpty, "a delayed A must not mint above B's reservation")
            let queuedBeforeLatestReservation = await registry.filterStillCurrent([first])
            XCTAssertTrue(queuedBeforeLatestReservation.isEmpty, "the coordinator's queued worker must reject A")
            await registry.recordIfNotSuperseded([first])
            let afterLateAcknowledgement = await registry.config(for: original.id)
            XCTAssertEqual(afterLateAcknowledgement, original, "an in-flight A acknowledgement must not replace B's intent")

            let staleInitial = await registry.initialVersions(for: [firstEdit], capturedAt: firstQueuedAt)
            let currentInitial = await registry.initialVersions(for: [latestEdit], capturedAt: firstQueuedAt)
            XCTAssertTrue(staleInitial.isEmpty)
            XCTAssertEqual(currentInitial, [latest], "initial upload must reuse the exact reservation and original queue time")
            let retry = await registry.changedVersions(
                for: [latestEdit], modifiedAt: latestQueuedAt.addingTimeInterval(30)
            )
            XCTAssertEqual(retry, [latest], "retry capture time must not change the reserved wire version or original queue time")

            await registry.recordIfNotSuperseded([latest])
            let staleAfterSuccess = await registry.changedVersions(for: [firstEdit], modifiedAt: firstQueuedAt)
            XCTAssertTrue(staleAfterSuccess.isEmpty, "acknowledging B must not reopen the earlier A capture")
            await registry.recordIfNotSuperseded([first])
            let finalConfig = await registry.config(for: original.id)
            let finalTimestamp = await registry.modifiedAt(for: original.id)
            XCTAssertEqual(finalConfig, latestEdit)
            XCTAssertEqual(finalTimestamp, latest.modifiedAt)
        }
    }

    func testExplicitReservationsAllowIntentionalReversionAtTheSameQueueTime() async throws {
        try await withRegistry { registry in
            let firstEdit = localHost("A")
            var secondEdit = firstEdit
            secondEdit.displayName = "B"
            let queuedAt = Date()
            await registry.reserveHostEdits([firstEdit], modifiedAt: queuedAt)
            let firstVersions = await registry.changedVersions(for: [firstEdit], modifiedAt: queuedAt)
            let first = try XCTUnwrap(firstVersions.first)
            await registry.reserveHostEdits([secondEdit], modifiedAt: queuedAt)
            let secondVersions = await registry.changedVersions(for: [secondEdit], modifiedAt: queuedAt)
            let second = try XCTUnwrap(secondVersions.first)
            await registry.recordIfNotSuperseded([second])
            await registry.reserveHostEdits([firstEdit], modifiedAt: queuedAt)
            let revertedVersions = await registry.changedVersions(for: [firstEdit], modifiedAt: queuedAt)
            let reverted = try XCTUnwrap(revertedVersions.first)

            XCTAssertGreaterThan(reverted.modifiedAt, second.modifiedAt)
            XCTAssertEqual(reverted.queuedAt, queuedAt)
            let oldCandidates = await registry.filterStillCurrent([first, second])
            XCTAssertTrue(oldCandidates.isEmpty, "equal original times must not make old wire versions current")
            let oldSecondCapture = await registry.changedVersions(for: [secondEdit], modifiedAt: queuedAt)
            XCTAssertTrue(oldSecondCapture.isEmpty)
            // A caller with the same config and queue time is indistinguishable
            // from this latest A; reusing its version still sends only current A.
            let identicalCapture = await registry.changedVersions(for: [firstEdit], modifiedAt: queuedAt)
            XCTAssertEqual(identicalCapture, [reverted])
            await registry.recordIfNotSuperseded(identicalCapture)
            let finalConfig = await registry.config(for: firstEdit.id)
            XCTAssertEqual(finalConfig, firstEdit)
        }
    }

    func testExplicitReservationsAreSupersededByRemoteAcceptanceAndDeletion() async throws {
        try await withRegistry { registry in
            let local = localHost()
            var remote = local
            remote.displayName = "Newer peer"
            let queuedAt = Date().addingTimeInterval(60)
            await registry.reserveHostEdits([local], modifiedAt: queuedAt)
            let reservedVersions = await registry.changedVersions(for: [local], modifiedAt: queuedAt)
            let reserved = try XCTUnwrap(reservedVersions.first)
            await registry.applyBatch(
                [CloudSyncHostVersion(config: remote, modifiedAt: reserved.modifiedAt.addingTimeInterval(1))],
                confirmingDeletions: []
            )
            let staleAfterRemote = await registry.changedVersions(for: [local], modifiedAt: queuedAt)
            let staleCandidates = await registry.filterStillCurrent([reserved])
            XCTAssertTrue(staleAfterRemote.isEmpty)
            XCTAssertTrue(staleCandidates.isEmpty, "actual remote acceptance invalidates an explicit reservation even after clock rollback")
            await registry.recordIfNotSuperseded([reserved])
            let acceptedRemote = await registry.config(for: local.id)
            XCTAssertEqual(acceptedRemote, remote)

            let recoveryCapture = queuedAt.addingTimeInterval(1)
            let recoveryOrder = CloudSyncHostSnapshotOrder()
            let staleInitial = await registry.initialVersions(for: [local], capturedAt: recoveryCapture)
            XCTAssertTrue(staleInitial.isEmpty)
            let recovery = await registry.initialVersions(
                for: [remote], capturedAt: recoveryCapture, snapshotOrder: recoveryOrder
            )
            XCTAssertEqual(recovery, [
                CloudSyncHostVersion(
                    config: remote, modifiedAt: reserved.modifiedAt.addingTimeInterval(1),
                    queuedAt: recoveryCapture, snapshotOrder: recoveryOrder
                )
            ], "recovery must republish the current accepted peer state")
            let recoveryCandidates = await registry.filterStillCurrent(recovery)
            XCTAssertEqual(recoveryCandidates, recovery)

            await registry.reserveHostEdits([local], modifiedAt: queuedAt)
            let afterRemoteVersions = await registry.changedVersions(for: [local], modifiedAt: queuedAt)
            let afterRemote = try XCTUnwrap(afterRemoteVersions.first)
            XCTAssertGreaterThan(afterRemote.modifiedAt, reserved.modifiedAt)
            let supersededRecovery = await registry.filterStillCurrent(recovery)
            XCTAssertTrue(supersededRecovery.isEmpty, "a new local reservation must supersede recovery's earlier snapshot")
            await registry.markPendingDeletion(local.id)
            let deletingCandidates = await registry.filterStillCurrent([afterRemote])
            XCTAssertTrue(deletingCandidates.isEmpty)
            await registry.confirmDeletion(local.id)
            let staleAfterDeletion = await registry.changedVersions(for: [local], modifiedAt: queuedAt)
            XCTAssertTrue(staleAfterDeletion.isEmpty, "confirming deletion must not reopen the queued save")
            await registry.recordIfNotSuperseded([afterRemote])
            let deletedConfig = await registry.config(for: local.id)
            XCTAssertNil(deletedConfig)
            await registry.reserveHostEdits([local], modifiedAt: queuedAt)
            let recreatedVersions = await registry.changedVersions(for: [local], modifiedAt: queuedAt)
            let recreated = try XCTUnwrap(recreatedVersions.first)
            XCTAssertGreaterThan(recreated.modifiedAt, afterRemote.modifiedAt)
            let recreatedCandidates = await registry.filterStillCurrent([recreated])
            XCTAssertEqual(recreatedCandidates, [recreated])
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
