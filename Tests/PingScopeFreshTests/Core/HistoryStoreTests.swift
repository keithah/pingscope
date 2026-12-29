import XCTest
import SQLite3
@testable import PingScopeCore

final class HistoryStoreTests: XCTestCase {
    func testUnsyncedPaginationKeepsTimestampTiesAfterCursorRowIsDeleted() async throws {
        let url = temporaryHistoryURL()
        let store = SQLiteHistoryStore(url: url)
        let base = Date()
        let tiedIDs = try (1...3).map {
            try XCTUnwrap(UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", $0)))
        }
        let tied = tiedIDs.map {
            PingResult(id: $0, hostID: UUID(), timestamp: base, latency: .milliseconds(1), failureReason: nil)
        }
        let newer = PingResult.success(hostID: UUID(), latency: .milliseconds(2), timestamp: base.addingTimeInterval(1))
        let older = PingResult.success(hostID: UUID(), latency: .milliseconds(3), timestamp: base.addingTimeInterval(-1))
        try await store.appendAndWait([tied[1], older, tied[2], newer, tied[0]])

        let first = try await store.unsyncedSamples(limit: 2, after: nil)
        XCTAssertEqual(first.map(\.id), [newer.id, tiedIDs[2]])
        let cursor = PingHistoryOutboxCursor(sample: try XCTUnwrap(first.last))
        try await store.deleteSamples(ids: [cursor.id])
        let next = try await store.unsyncedSamples(limit: 2, after: cursor)
        XCTAssertEqual(next.map(\.id), [tiedIDs[1], tiedIDs[0]])
        let last = try await store.unsyncedSamples(
            limit: 2, after: PingHistoryOutboxCursor(sample: try XCTUnwrap(next.last))
        )
        XCTAssertEqual(last.map(\.id), [older.id])

        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
        defer { sqlite3_close(db) }
        let plan = try queryPlanDetails(db: db, sql: """
            EXPLAIN QUERY PLAN SELECT id FROM ping_samples
            WHERE synced = 0 AND (timestamp, id) < (0, 'cursor')
            ORDER BY timestamp DESC, id DESC LIMIT 2;
            """)
        XCTAssertTrue(plan.contains { $0.contains("ping_samples_unsynced_time_id") }, plan.joined(separator: "\n"))
        XCTAssertFalse(plan.contains { $0.contains("USE TEMP B-TREE") }, plan.joined(separator: "\n"))
    }

    func testUnsyncedCandidateLookupExcludesConfirmedDeletionsAndAcknowledgedRows() async throws {
        let store = SQLiteHistoryStore(url: temporaryHistoryURL())
        let live = PingResult.success(hostID: UUID(), latency: .milliseconds(1))
        let deleted = PingResult.success(hostID: UUID(), latency: .milliseconds(2))
        let acknowledged = PingResult.success(hostID: UUID(), latency: .milliseconds(3))
        try await store.appendAndWait([live, deleted, acknowledged])
        try await store.deleteSamplesAndMarkPendingDeletions(ids: [deleted.id])
        try await store.confirmSampleDeletions([deleted.id])
        try await store.markSamplesSynced(ids: [acknowledged.id])

        let candidates = try await store.unsyncedSampleIDs(matching: [live.id, deleted.id, acknowledged.id, UUID()])
        let tombstones = try await store.pendingSampleDeletions()
        XCTAssertEqual(candidates, [live.id])
        XCTAssertTrue(tombstones.isEmpty)
    }

    func testPendingDeletionQueriesBoundWorkAndPropagateStorageFailures() async throws {
        let url = temporaryHistoryURL()
        let store = SQLiteHistoryStore(url: url)
        let ids = (0..<501).map { _ in UUID() }
        try await store.markPendingSampleDeletions(ids)
        let batch = try await store.pendingSampleDeletionBatch(limit: 200)
        let matching = try await store.pendingSampleDeletions(matching: [ids[450], UUID()])
        XCTAssertEqual(batch, Array(ids.sorted { $0.uuidString < $1.uuidString }.prefix(200)))
        XCTAssertEqual(matching, [ids[450]])
        try executeHistorySQL("DROP TABLE pending_sample_deletions;", url: url)
        do {
            try await store.markPendingSampleDeletions([UUID()])
            XCTFail("a failed mark must not look like a durable deletion")
        } catch {}
        do {
            _ = try await store.pendingSampleDeletions()
            XCTFail("a read error must not look like an empty outbox")
        } catch {}
        do {
            try await store.confirmSampleDeletions([ids[0]])
            XCTFail("a failed acknowledgement must stop the drain")
        } catch {}
    }

    func testPendingDeletionPaginationAdvancesAfterAcknowledgedCursorUsingIndex() async throws {
        let url = temporaryHistoryURL()
        let store = SQLiteHistoryStore(url: url)
        let ids = try (1...5).map {
            try XCTUnwrap(UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", $0)))
        }
        try await store.markPendingSampleDeletions([ids[3], ids[1], ids[4], ids[0], ids[2]])

        let first = try await store.pendingSampleDeletionBatch(limit: 2, after: nil)
        let shortPage = try await store.pendingSampleDeletionBatch(limit: 2)
        XCTAssertEqual(first, Array(ids.prefix(2)))
        XCTAssertEqual(shortPage, first)
        let cursor = try XCTUnwrap(first.last)
        try await store.confirmSampleDeletions([cursor])
        let second = try await store.pendingSampleDeletionBatch(limit: 2, after: cursor)
        XCTAssertEqual(second, Array(ids[2...3]))
        let final = try await store.pendingSampleDeletionBatch(limit: 2, after: second.last)
        XCTAssertEqual(final, [ids[4]])
        let retained = try await store.pendingSampleDeletions()
        XCTAssertEqual(retained, Set(ids).subtracting([cursor]))

        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
        defer { sqlite3_close(db) }
        let plan = try queryPlanDetails(db: db, sql: """
            EXPLAIN QUERY PLAN SELECT id FROM pending_sample_deletions
            WHERE id > 'cursor' ORDER BY id ASC LIMIT 2;
            """)
        XCTAssertTrue(plan.contains { $0.contains("SEARCH pending_sample_deletions USING COVERING INDEX") }, plan.joined(separator: "\n"))
        XCTAssertFalse(plan.contains { $0.contains("USE TEMP B-TREE") }, plan.joined(separator: "\n"))
        try executeHistorySQL("DROP TABLE pending_sample_deletions;", url: url)
        do {
            _ = try await store.pendingSampleDeletionBatch(limit: 2, after: cursor)
            XCTFail("a paged read failure must not look like the end of the outbox")
        } catch {}
    }

    func testRemoteInsertChecksTombstonesInItsWriteTransaction() async throws {
        let store = SQLiteHistoryStore(url: temporaryHistoryURL())
        let hostID = UUID()
        let deleted = PingResult.success(hostID: hostID, latency: .milliseconds(1))
        let visible = PingResult.success(hostID: hostID, latency: .milliseconds(2))
        try await store.markPendingSampleDeletions([deleted.id])
        try await store.upsertRemoteSamples([deleted, visible])
        let rows = await store.samples(hostID: hostID, since: .distantPast, limit: 10)
        XCTAssertEqual(rows.map(\.id), [visible.id])
    }

    func testSampleDeletionAndTombstoneCommitTogetherAndRollBackTogether() async throws {
        let url = temporaryHistoryURL()
        let store = SQLiteHistoryStore(url: url)
        let sample = PingResult.success(hostID: UUID(), latency: .milliseconds(1))
        try await store.appendAndWait([sample])
        try installFailingHistoryPruneTrigger(url: url)
        do {
            try await store.deleteSamplesAndMarkPendingDeletions(ids: [sample.id])
            XCTFail("delete should fail")
        } catch {}
        let failedPending = try await SQLiteHistoryStore(url: url).pendingSampleDeletions()
        let retained = await store.samples(hostID: sample.hostID, since: .distantPast, limit: 10)
        XCTAssertTrue(failedPending.isEmpty, "a failed row delete must roll back its tombstone")
        XCTAssertEqual(retained.map(\.id), [sample.id])

        try removeFailingHistoryPruneTrigger(url: url)
        try await store.deleteSamplesAndMarkPendingDeletions(ids: [sample.id])
        let reopened = SQLiteHistoryStore(url: url)
        let pending = try await reopened.pendingSampleDeletions()
        let rows = await reopened.samples(hostID: sample.hostID, since: .distantPast, limit: 10)
        XCTAssertEqual(pending, [sample.id])
        XCTAssertTrue(rows.isEmpty)
    }

    func testRejectedHostReceiptKeepsTheFirstValueAndRemovesOnlyOneHost() async throws {
        let url = temporaryHistoryURL()
        let store = SQLiteHistoryStore(url: url)
        let id = UUID(), otherID = UUID()
        let wire = Date(timeIntervalSince1970: 200_000)
        let received = Date(timeIntervalSince1970: 100)
        _ = try await store.rejectedHostVersionReceipt(hostID: id, wireModifiedAt: wire, receivedAtIfNew: received)
        _ = try await store.rejectedHostVersionReceipt(hostID: otherID, wireModifiedAt: wire, receivedAtIfNew: received)
        let first = try await SQLiteHistoryStore(url: url).rejectedHostVersionReceipt(
            hostID: id, wireModifiedAt: wire, receivedAtIfNew: wire
        )
        XCTAssertEqual(first, received)
        try await store.removeRejectedHostVersions(hostID: id)
        let removed = try await store.rejectedHostVersionReceipt(hostID: id, wireModifiedAt: wire, receivedAtIfNew: nil)
        let preserved = try await store.rejectedHostVersionReceipt(hostID: otherID, wireModifiedAt: wire, receivedAtIfNew: nil)
        XCTAssertNil(removed)
        XCTAssertEqual(preserved, received)
    }

    func testPendingSampleDeletionsSurviveReopenAndPartialConfirmationWithoutEviction() async throws {
        let url = temporaryHistoryURL()
        let ids = (0..<10_001).map { _ in UUID() }
        let store = SQLiteHistoryStore(url: url)
        try await store.markPendingSampleDeletions(ids)
        try await store.markPendingSampleDeletions(Array(ids.prefix(3)))

        let reopened = SQLiteHistoryStore(url: url)
        let pending = try await reopened.pendingSampleDeletions()
        XCTAssertEqual(pending, Set(ids))
        try await reopened.confirmSampleDeletions(Array(ids.prefix(2)))
        try await reopened.confirmSampleDeletions([ids[0], UUID()])

        let remaining = try await SQLiteHistoryStore(url: url).pendingSampleDeletions()
        XCTAssertEqual(remaining, Set(ids.dropFirst(2)))
        try await reopened.confirmSampleDeletions(Array(ids.dropFirst(2)))
        let empty = try await SQLiteHistoryStore(url: url).pendingSampleDeletions()
        XCTAssertTrue(empty.isEmpty)
    }

    func testWeeklyDigestIgnoresNonFiniteLossWithoutChangingNumericLoss() async throws {
        let store = SQLiteHistoryStore(url: temporaryHistoryURL())
        let hostID = UUID()
        let now = Date()
        let losses: [Double] = [.nan, .infinity, -.infinity, 0, 0.25, 1]
        let samples = losses.enumerated().map { index, loss in
            var sample = PingResult.success(
                hostID: hostID,
                latency: .milliseconds(10),
                timestamp: now.addingTimeInterval(Double(index))
            )
            var telemetry = StarlinkTelemetry(state: "CONNECTED")
            telemetry.popPingDropRate = loss
            sample.metadata = ProbeMetadata(starlink: telemetry)
            return sample
        }
        try await store.appendAndWait(samples)

        let digest = await store.weeklyDigestSamples(
            hostIDs: [hostID], since: now, through: now.addingTimeInterval(10)
        )
        XCTAssertEqual(digest.map(\.lossFractionOverride), [nil, nil, nil, 0, 0.25, 1])
    }

    func testSQLiteHistoryStoreRoundTripsLocatedAndUnlocatedSamples() async throws {
        let url = temporaryHistoryURL()
        let host = HostConfig(displayName: "Example", address: "example.com")
        let base = Date(timeIntervalSince1970: 900)
        let location = try XCTUnwrap(SampleLocation(
            latitude: 37.7749,
            longitude: -122.4194,
            horizontalAccuracy: 12.5,
            networkName: "Wi-Fi",
            networkInterface: "wifi"
        ))
        let store = SQLiteHistoryStore(url: url)

        await store.append(.success(
            hostID: host.id,
            latency: .milliseconds(12),
            timestamp: base,
            location: location,
            networkInterface: "wifi",
            networkName: "Office Wi-Fi",
            isVPN: true
        ).withHostMetadata(from: host))
        await store.append(.failure(
            hostID: host.id,
            reason: .timeout,
            timestamp: base.addingTimeInterval(1)
        ).withHostMetadata(from: host))

        let samples = await SQLiteHistoryStore(url: url).samples(
            hostID: host.id,
            since: base.addingTimeInterval(-1),
            limit: 10
        )

        XCTAssertEqual(samples.count, 2)
        XCTAssertEqual(samples[0].location, location)
        XCTAssertEqual(samples[0].networkInterface, "wifi")
        XCTAssertEqual(samples[0].networkName, "Office Wi-Fi")
        XCTAssertTrue(samples[0].isVPN)
        XCTAssertNil(samples[1].location)
        XCTAssertNil(samples[1].networkInterface)
        XCTAssertNil(samples[1].networkName)
        XCTAssertFalse(samples[1].isVPN)
    }

    func testSQLiteHistoryStoreMigratesLegacySchemaAndReadsOldRowsWithoutLocation() async throws {
        let url = temporaryHistoryURL()
        let host = HostConfig(displayName: "Legacy", address: "legacy.example.com")
        let timestamp = Date(timeIntervalSince1970: 950)
        try createLegacyHistoryDatabase(url: url, host: host, timestamp: timestamp)

        let store = SQLiteHistoryStore(url: url)
        let samples = await store.samples(hostID: host.id, since: timestamp.addingTimeInterval(-1), limit: 10)

        XCTAssertEqual(samples.count, 1)
        XCTAssertNil(samples[0].location)
        XCTAssertNil(samples[0].networkInterface)
        XCTAssertNil(samples[0].networkName)
        XCTAssertFalse(samples[0].isVPN)
        XCTAssertEqual(try historyColumnNames(url: url).intersection([
            "latitude", "longitude", "horizontal_accuracy", "network_name", "network_interface",
            "network_interface_top", "network_name_top", "is_vpn"
        ]).count, 8)
    }

    func testSQLiteHistoryStoreToleratesConcurrentColumnMigrationDuplicate() async throws {
        let url = temporaryHistoryURL()
        let host = HostConfig(displayName: "Legacy", address: "legacy.example.com")
        let timestamp = Date(timeIntervalSince1970: 950)
        try createLegacyHistoryDatabase(url: url, host: host, timestamp: timestamp)
        let barrier = ColumnMigrationBarrier()

        let first = SQLiteHistoryStore(
            url: url,
            columnMigrationHookForTesting: { _, _ in barrier.arrive() }
        )
        let second = SQLiteHistoryStore(
            url: url,
            columnMigrationHookForTesting: { _, _ in barrier.arrive() }
        )

        let counts = await withTaskGroup(of: Int.self, returning: [Int].self) { group in
            group.addTask {
                await first.samples(hostID: host.id, since: timestamp.addingTimeInterval(-1), limit: 10).count
            }
            group.addTask {
                await second.samples(hostID: host.id, since: timestamp.addingTimeInterval(-1), limit: 10).count
            }
            var results: [Int] = []
            for await count in group { results.append(count) }
            return results
        }

        XCTAssertFalse(barrier.timedOut, "both stores must reach the migration barrier")
        XCTAssertEqual(counts, [1, 1], "both concurrent opens must succeed when one loses the ADD COLUMN race")
        XCTAssertTrue(try historyColumnNames(url: url).contains("latitude"))
    }

    func testSQLiteHistoryStoreKeepsRowsWithPartialOrCorruptCoordinates() async throws {
        let url = temporaryHistoryURL()
        let host = HostConfig(displayName: "Example", address: "example.com")
        let base = Date(timeIntervalSince1970: 975)
        let store = SQLiteHistoryStore(url: url)
        await store.append(.success(hostID: host.id, latency: .milliseconds(10), timestamp: base).withHostMetadata(from: host))
        try insertRawLocations(host: host, startingAt: base.addingTimeInterval(1), url: url)

        let samples = await store.samples(hostID: host.id, since: base, limit: 10)

        XCTAssertEqual(samples.count, 4)
        XCTAssertTrue(samples.allSatisfy { $0.location == nil })
        XCTAssertTrue(samples.allSatisfy { $0.latency != nil })
    }

    func testSQLiteHistoryStorePruneWALCheckpointOnlyRunsWhenExpiredRowsExist() async throws {
        let url = temporaryHistoryURL()
        let host = HostConfig(displayName: "Example", address: "example.com")
        let base = Date(timeIntervalSince1970: 2_000)
        let store = SQLiteHistoryStore(url: url, retention: .days(3650))
        let expired = PingResult.success(
            hostID: host.id,
            latency: .milliseconds(12),
            timestamp: base
        ).withHostMetadata(from: host)
        let retained = PingResult.success(
            hostID: host.id,
            latency: .milliseconds(15),
            timestamp: base.addingTimeInterval(2_000)
        ).withHostMetadata(from: host)
        try await store.appendAndWait([expired, retained])

        let walURL = URL(fileURLWithPath: url.path + "-wal")
        func walSize() -> UInt64 {
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: walURL.path),
                  let size = attributes[.size] as? NSNumber else { return 0 }
            return size.uint64Value
        }
        XCTAssertGreaterThan(walSize(), 0, "the committed rows should be in WAL frames")

        // Cutoff before every row: nothing expired, so the empty prune must not
        // run a checkpoint. A PASSIVE checkpoint writes WAL frames into the
        // main DB file; its bytes must stay unchanged on an empty prune.
        let mainBeforePrune = try Data(contentsOf: url)
        await store.prune(olderThan: base.addingTimeInterval(-1_000))
        let mainAfterEmptyPrune = try Data(contentsOf: url)
        XCTAssertEqual(mainAfterEmptyPrune, mainBeforePrune, "empty prune must not checkpoint WAL frames")

        // Cutoff between the rows: pruning reclaims the expired row and runs a
        // PASSIVE checkpoint that copies frames into the main DB file.
        await store.prune(olderThan: base.addingTimeInterval(1_000))
        let mainAfterExpiredPrune = try Data(contentsOf: url)
        XCTAssertNotEqual(mainAfterExpiredPrune, mainBeforePrune, "non-empty prune should checkpoint WAL frames")
        let remaining = await store.samples(hostID: host.id, since: .distantPast, limit: 10)
        XCTAssertEqual(remaining.map(\.id), [retained.id])
    }

    func testSQLiteHistoryStoreRetentionIsConfiguredPerStore() async throws {
        let defaultURL = temporaryHistoryURL()
        let thirtyDayURL = temporaryHistoryURL()
        let host = HostConfig(displayName: "Example", address: "example.com")
        let now = Date()
        let twentyDaysAgo = now.addingTimeInterval(-20 * 86_400)
        let defaultStore = SQLiteHistoryStore(url: defaultURL)
        let thirtyDayStore = SQLiteHistoryStore(url: thirtyDayURL, retention: .days(30))

        for store in [defaultStore, thirtyDayStore] {
            await store.append(.success(hostID: host.id, latency: .milliseconds(20), timestamp: twentyDaysAgo).withHostMetadata(from: host))
            await store.append(.success(hostID: host.id, latency: .milliseconds(1), timestamp: now).withHostMetadata(from: host))
        }

        let defaultSamples = await defaultStore.samples(hostID: host.id, since: twentyDaysAgo.addingTimeInterval(-1), limit: 10)
        let thirtyDaySamples = await thirtyDayStore.samples(hostID: host.id, since: twentyDaysAgo.addingTimeInterval(-1), limit: 10)

        XCTAssertEqual(defaultSamples.count, 1)
        XCTAssertEqual(thirtyDaySamples.count, 2)
    }

    func testSQLiteHistoryStorePersistsSuccessAndFailureSamples() async throws {
        let url = temporaryHistoryURL()
        let hostID = UUID()
        let base = Date(timeIntervalSince1970: 1_000)
        let store = SQLiteHistoryStore(url: url)
        await store.append(.success(
            hostID: hostID,
            latency: .milliseconds(17),
            timestamp: base,
            metadata: ProbeMetadata(note: "ok")
        ).withHostMetadata(from: HostConfig(id: hostID, displayName: "Example", address: "example.com")))
        await store.append(.failure(
            hostID: hostID,
            reason: .timeout,
            timestamp: base.addingTimeInterval(1),
            metadata: ProbeMetadata(note: "late")
        ).withHostMetadata(from: HostConfig(id: hostID, displayName: "Example", address: "example.com")))

        let reloaded = SQLiteHistoryStore(url: url)
        let samples = await reloaded.samples(hostID: hostID, since: base.addingTimeInterval(-1), limit: 10)

        XCTAssertEqual(samples.count, 2)
        XCTAssertEqual(try XCTUnwrap(samples[0].latency).milliseconds, 17, accuracy: 0.01)
        XCTAssertEqual(samples[0].metadata.note, "ok")
        XCTAssertEqual(samples[1].failureReason, .timeout)
        XCTAssertEqual(samples[1].metadata.note, "late")
    }

    func testSQLiteHistoryStoreRejectsCorruptStoredLatenciesWithoutTrapping() async throws {
        let url = temporaryHistoryURL()
        let host = HostConfig(displayName: "Example", address: "example.com")
        let store = SQLiteHistoryStore(url: url)
        let base = Date()
        await store.append(.success(
            hostID: host.id,
            latency: .milliseconds(10),
            timestamp: base
        ).withHostMetadata(from: host))

        try insertRawLatencies(
            [-1, 3_600_001, .infinity],
            host: host,
            startingAt: base.addingTimeInterval(1),
            url: url
        )

        let samples = await store.samples(hostID: host.id, since: base, limit: 10)

        XCTAssertEqual(samples.count, 4)
        XCTAssertNotNil(samples[0].latency)
        XCTAssertTrue(samples.dropFirst().allSatisfy { $0.latency == nil })
    }

    func testSQLiteHistoryStorePersistsStarlinkMetadata() async throws {
        let url = temporaryHistoryURL()
        let host = HostConfig.defaultStarlinkDish
        let base = Date(timeIntervalSince1970: 1_500)
        let store = SQLiteHistoryStore(url: url)
        await store.append(.success(
            hostID: host.id,
            latency: .milliseconds(38),
            timestamp: base,
            metadata: ProbeMetadata(
                note: "state=CONNECTED",
                starlink: StarlinkTelemetry(
                    state: "CONNECTED",
                    popPingDropRate: 0.2,
                    downlinkThroughputBps: 99_000_000,
                    activeAlerts: ["obstructed"]
                )
            )
        ).withHostMetadata(from: host))

        let reloaded = SQLiteHistoryStore(url: url)
        let samples = await reloaded.samples(hostID: host.id, since: base.addingTimeInterval(-1), limit: 10)

        XCTAssertEqual(samples.count, 1)
        XCTAssertEqual(samples[0].metadata.note, "state=CONNECTED")
        XCTAssertEqual(samples[0].metadata.starlink?.state, "CONNECTED")
        XCTAssertEqual(samples[0].metadata.starlink?.popPingDropRate, 0.2)
        XCTAssertEqual(samples[0].metadata.starlink?.activeAlerts, ["obstructed"])
    }

    func testSQLiteHistoryStoreStoresJSONOnlyForStructuredMetadata() async throws {
        let url = temporaryHistoryURL()
        let host = HostConfig(displayName: "Example", address: "example.com")
        let starlinkHost = HostConfig.defaultStarlinkDish
        let store = SQLiteHistoryStore(url: url)
        await store.append(.success(
            hostID: host.id,
            latency: .milliseconds(17),
            timestamp: Date(timeIntervalSince1970: 1_600),
            metadata: ProbeMetadata(note: "note-only")
        ).withHostMetadata(from: host))
        await store.append(.success(
            hostID: starlinkHost.id,
            latency: .milliseconds(38),
            timestamp: Date(timeIntervalSince1970: 1_601),
            metadata: ProbeMetadata(
                note: "state=CONNECTED",
                starlink: StarlinkTelemetry(state: "CONNECTED")
            )
        ).withHostMetadata(from: starlinkHost))

        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
        defer { sqlite3_close(db) }

        let noteOnlyJSON = try metadataJSON(hostID: host.id, db: db)
        let starlinkJSON = try metadataJSON(hostID: starlinkHost.id, db: db)

        XCTAssertNil(noteOnlyJSON)
        XCTAssertNotNil(starlinkJSON)
    }

    func testSQLiteHistoryStorePrunesByRetention() async throws {
        let url = temporaryHistoryURL()
        let hostID = UUID()
        let host = HostConfig(id: hostID, displayName: "Example", address: "example.com")
        let base = Date(timeIntervalSince1970: 2_000)
        let store = SQLiteHistoryStore(url: url, retention: .seconds(60))

        await store.append(.success(hostID: hostID, latency: .milliseconds(10), timestamp: base).withHostMetadata(from: host))
        await store.append(.success(hostID: hostID, latency: .milliseconds(20), timestamp: base.addingTimeInterval(120)).withHostMetadata(from: host))

        let samples = await store.samples(hostID: hostID, since: base.addingTimeInterval(-10), limit: 10)

        XCTAssertEqual(samples.map { Int($0.latency?.milliseconds ?? 0) }, [20])
    }

    func testInvalidRetentionUsesSevenDayDefaultWithoutMirroringRecentHistoryDeletion() async throws {
        for retention: Duration in [.zero, .seconds(-1)] {
            let store = SQLiteHistoryStore(url: temporaryHistoryURL(), retention: retention)
            store.setRetentionPruneHandler { _ in }
            let hostID = UUID()
            let now = Date()
            let expired = PingResult.success(hostID: hostID, latency: .milliseconds(1), timestamp: now.addingTimeInterval(-8 * 86_400))
            let recent = PingResult.success(hostID: hostID, latency: .milliseconds(2), timestamp: now.addingTimeInterval(-3_600))
            let latest = PingResult.success(hostID: hostID, latency: .milliseconds(3), timestamp: now)
            try await store.appendAndWait([expired, recent])
            try await store.appendAndWait([latest])

            let rows = await store.samples(hostID: hostID, since: .distantPast, limit: 10)
            let pending = try await store.pendingSampleDeletions()
            XCTAssertEqual(Set(rows.map(\.id)), [recent.id, latest.id])
            XCTAssertEqual(pending, [expired.id])
        }
    }

    func testSQLiteHistoryStoreSampleIDsOlderThanReturnsOldestFirstWithLimit() async throws {
        let url = temporaryHistoryURL()
        let hostID = UUID()
        let host = HostConfig(id: hostID, displayName: "Example", address: "example.com")
        let base = Date(timeIntervalSince1970: 2_000)
        let store = SQLiteHistoryStore(url: url, retention: .days(3650))
        let old1 = PingResult.success(hostID: hostID, latency: .milliseconds(10), timestamp: base).withHostMetadata(from: host)
        let old2 = PingResult.success(hostID: hostID, latency: .milliseconds(20), timestamp: base.addingTimeInterval(10)).withHostMetadata(from: host)
        let recent = PingResult.success(hostID: hostID, latency: .milliseconds(30), timestamp: base.addingTimeInterval(100)).withHostMetadata(from: host)
        await store.append([old1, old2, recent])

        let cutoff = base.addingTimeInterval(50)
        let allOlder = try await store.sampleIDs(olderThan: cutoff, limit: 10)
        XCTAssertEqual(allOlder, [old1.id, old2.id])
        let firstOnly = try await store.sampleIDs(olderThan: cutoff, limit: 1)
        XCTAssertEqual(firstOnly, [old1.id])
        let none = try await store.sampleIDs(olderThan: cutoff, limit: 0)
        XCTAssertEqual(none, [])
    }

    func testRetentionPruneHandlerFiresWithPrunedIDsAfterAppend() async throws {
        final class IDRecorder: @unchecked Sendable {
            private let lock = NSLock()
            private var ids: [UUID] = []
            func record(_ newIDs: [UUID]) { lock.withLock { ids.append(contentsOf: newIDs) } }
            var recorded: [UUID] { lock.withLock { ids } }
        }
        for shouldMirror in [true, false] {
            let url = temporaryHistoryURL()
            let hostID = UUID()
            let host = HostConfig(id: hostID, displayName: "Example", address: "example.com")
            let base = Date(timeIntervalSince1970: 2_000)
            let store = SQLiteHistoryStore(url: url, retention: .seconds(60))
            let recorder = IDRecorder()
            let callback = expectation(description: "Append retention reports pruned IDs, mirroring=\(shouldMirror)")
            store.setRetentionPruneHandler(shouldMirrorDeletions: { shouldMirror }) { ids in
                recorder.record(ids)
                callback.fulfill()
            }

            let old = PingResult.success(hostID: hostID, latency: .milliseconds(10), timestamp: base).withHostMetadata(from: host)
            await store.append(old)
            await store.append(.success(hostID: hostID, latency: .milliseconds(20), timestamp: base.addingTimeInterval(120)).withHostMetadata(from: host))

            let pending = try await SQLiteHistoryStore(url: url).pendingSampleDeletions()
            XCTAssertEqual(pending, shouldMirror ? [old.id] : [], "only enabled mirroring persists a tombstone")

            await fulfillment(of: [callback], timeout: 2)
            XCTAssertEqual(recorder.recorded, [old.id], "append callbacks retain IDs even when mirroring is disabled")
        }
    }

    func testExplicitRetentionPrunePreservesMirroringPolicyAndTransactionRollback() async throws {
        for shouldMirror in [false, true] {
            let url = temporaryHistoryURL()
            let host = HostConfig(displayName: "Example", address: "example.com")
            let base = Date(timeIntervalSince1970: 2_000)
            let expired = PingResult.success(hostID: host.id, latency: .milliseconds(10), timestamp: base)
                .withHostMetadata(from: host)
            let retained = PingResult.success(hostID: host.id, latency: .milliseconds(20), timestamp: base.addingTimeInterval(120))
                .withHostMetadata(from: host)
            let store = SQLiteHistoryStore(url: url)
            store.setRetentionPruneHandler(shouldMirrorDeletions: { shouldMirror }) { _ in }
            try await store.upsertRemoteSamples([expired, retained])
            try installFailingHistoryPruneTrigger(url: url)

            await store.prune(olderThan: base.addingTimeInterval(60))

            let afterFailure = await store.samples(hostID: host.id, since: .distantPast, limit: 10)
            let pendingAfterFailure = try await SQLiteHistoryStore(url: url).pendingSampleDeletions()
            XCTAssertEqual(Set(afterFailure.map(\.id)), [expired.id, retained.id])
            XCTAssertTrue(pendingAfterFailure.isEmpty, "a failed delete must roll back its mirroring tombstone")

            try removeFailingHistoryPruneTrigger(url: url)
            await store.prune(olderThan: base.addingTimeInterval(60))

            let afterSuccess = await store.samples(hostID: host.id, since: .distantPast, limit: 10)
            let pendingAfterSuccess = try await SQLiteHistoryStore(url: url).pendingSampleDeletions()
            XCTAssertEqual(afterSuccess.map(\.id), [retained.id])
            XCTAssertEqual(pendingAfterSuccess, shouldMirror ? [expired.id] : [])
        }
    }

    func testLocalBatchRetentionPrunePreservesBackfilledRowsInsertedInSameBatch() async throws {
        let url = temporaryHistoryURL()
        let host = HostConfig(displayName: "Backfill", address: "backfill.example.com")
        let now = Date()
        let backfilled = PingResult.success(
            hostID: host.id,
            latency: .milliseconds(40),
            timestamp: now.addingTimeInterval(-8 * 86_400)
        ).withHostMetadata(from: host)
        let preexistingExpired = PingResult.success(
            hostID: host.id,
            latency: .milliseconds(60),
            timestamp: now.addingTimeInterval(-9 * 86_400)
        ).withHostMetadata(from: host)
        let current = PingResult.success(
            hostID: host.id,
            latency: .milliseconds(10),
            timestamp: now
        ).withHostMetadata(from: host)
        do {
            let seedingStore = SQLiteHistoryStore(url: url, retention: .days(30))
            try await seedingStore.appendAndWait([preexistingExpired])
        }
        let store = SQLiteHistoryStore(url: url, retention: .days(7))

        try await store.appendAndWait([backfilled, current])

        let persisted = await store.samples(
            hostID: host.id,
            since: backfilled.timestamp.addingTimeInterval(-1),
            limit: 10
        )
        let revision = await store.historyRevision()
        XCTAssertEqual(Set(persisted.map(\.id)), Set([backfilled.id, current.id]))
        XCTAssertFalse(persisted.contains { $0.id == preexistingExpired.id })
        XCTAssertEqual(revision, 1)
    }

    func testSQLiteHistoryStoreFutureTimestampDoesNotPruneOtherHostsRecentHistory() async throws {
        let url = temporaryHistoryURL()
        let recentHost = HostConfig(displayName: "Recent", address: "recent.example.com")
        let futureHost = HostConfig(displayName: "Future", address: "future.example.com")
        let now = Date()
        let store = SQLiteHistoryStore(url: url, retention: .seconds(60))

        await store.append(.success(
            hostID: recentHost.id,
            latency: .milliseconds(10),
            timestamp: now.addingTimeInterval(-30)
        ).withHostMetadata(from: recentHost))
        await store.append(.success(
            hostID: futureHost.id,
            latency: .milliseconds(20),
            timestamp: now.addingTimeInterval(86_400)
        ).withHostMetadata(from: futureHost))

        let recentSamples = await store.samples(
            hostID: recentHost.id,
            since: now.addingTimeInterval(-60),
            limit: 10
        )

        XCTAssertEqual(recentSamples.count, 1)
        XCTAssertEqual(recentSamples.first?.latency?.milliseconds, 10)
    }

    func testSQLiteHistoryStoreReturnsLatestSamplesDescending() async throws {
        let url = temporaryHistoryURL()
        let host = HostConfig(displayName: "Example", address: "example.com")
        let other = HostConfig(displayName: "Other", address: "other.example.com")
        let base = Date(timeIntervalSince1970: 10_000)
        let store = SQLiteHistoryStore(url: url)

        for index in 0..<5 {
            await store.append(.success(
                hostID: host.id,
                latency: .milliseconds(Double(index)),
                timestamp: base.addingTimeInterval(Double(index))
            ).withHostMetadata(from: host))
        }
        await store.append(.success(
            hostID: other.id,
            latency: .milliseconds(99),
            timestamp: base.addingTimeInterval(99)
        ).withHostMetadata(from: other))

        let latest = await store.latestSamples(hostID: host.id, since: base, limit: 3)

        XCTAssertEqual(latest.map { Int($0.timestamp.timeIntervalSince1970) }, [10_004, 10_003, 10_002])
        XCTAssertEqual(latest.map(\.hostID), Array(repeating: host.id, count: 3))
    }

    func testSQLiteHistoryStoreLoadsOrderedWeeklyInputsForMultipleHostsInOneRequest() async throws {
        let url = temporaryHistoryURL()
        let first = HostConfig(displayName: "First", address: "first.example.com")
        let second = HostConfig(displayName: "Second", address: "second.example.com")
        let ignored = HostConfig(displayName: "Ignored", address: "ignored.example.com")
        let endingAt = Date(timeIntervalSince1970: 50_000)
        let store = SQLiteHistoryStore(url: url, retention: .days(30))
        var firstSuccess = PingResult.success(
            hostID: first.id,
            latency: .milliseconds(10),
            timestamp: endingAt.addingTimeInterval(-20),
            networkInterface: "wifi",
            networkName: "Office"
        ).withHostMetadata(from: first)
        firstSuccess.metadata = ProbeMetadata(
            starlink: StarlinkTelemetry(state: "CONNECTED", popPingDropRate: 0.25)
        )
        let rows = [
            PingResult.failure(
                hostID: second.id,
                reason: .timeout,
                timestamp: endingAt.addingTimeInterval(-10),
                networkInterface: "cellular"
            ).withHostMetadata(from: second),
            firstSuccess,
            PingResult.success(
                hostID: ignored.id,
                latency: .milliseconds(99),
                timestamp: endingAt.addingTimeInterval(-5)
            ).withHostMetadata(from: ignored),
            PingResult.success(
                hostID: first.id,
                latency: .milliseconds(20),
                timestamp: endingAt.addingTimeInterval(-30)
            ).withHostMetadata(from: first)
        ]
        try await store.appendAndWait(rows)

        let revision = await store.historyRevision()
        let inputs = await store.weeklyDigestSamples(
            hostIDs: [second.id, first.id],
            since: endingAt.addingTimeInterval(-100),
            through: endingAt
        )

        let expected = [rows[0], firstSuccess, rows[3]].sorted { lhs, rhs in
            if lhs.hostID != rhs.hostID { return lhs.hostID.uuidString < rhs.hostID.uuidString }
            if lhs.timestamp != rhs.timestamp { return lhs.timestamp < rhs.timestamp }
            return lhs.id.uuidString < rhs.id.uuidString
        }
        XCTAssertGreaterThan(revision, 0)
        XCTAssertEqual(inputs.map(\.id), expected.map(\.id))
        XCTAssertEqual(inputs.map(\.hostID), expected.map(\.hostID))
        let starlinkInput = try XCTUnwrap(inputs.first { $0.id == firstSuccess.id })
        XCTAssertEqual(starlinkInput.lossFractionOverride, 0.25)
        XCTAssertEqual(starlinkInput.networkInterface, "wifi")
        XCTAssertEqual(starlinkInput.networkName, "Office")
        XCTAssertFalse(try XCTUnwrap(inputs.first { $0.id == rows[0].id }).isSuccess)
    }

    func testInvalidRetentionFallsBackToDefaultInsteadOfWipingHistory() async throws {
        for invalidRetention in [Duration.zero, .seconds(-60)] {
            let url = temporaryHistoryURL()
            let host = HostConfig(displayName: "Retained", address: "example.com")
            let now = Date(timeIntervalSince1970: 52_000)
            let expired = PingResult.success(
                hostID: host.id,
                latency: .milliseconds(8),
                timestamp: now.addingTimeInterval(-8 * 86_400)
            ).withHostMetadata(from: host)
            let sixDaysOld = PingResult.success(
                hostID: host.id,
                latency: .milliseconds(9),
                timestamp: now.addingTimeInterval(-6 * 86_400)
            ).withHostMetadata(from: host)
            let old = PingResult.success(
                hostID: host.id,
                latency: .milliseconds(10),
                timestamp: now.addingTimeInterval(-120)
            ).withHostMetadata(from: host)
            let fresh = PingResult.success(
                hostID: host.id,
                latency: .milliseconds(12),
                timestamp: now
            ).withHostMetadata(from: host)
            do {
                let seedingStore = SQLiteHistoryStore(url: url, retention: .days(30))
                try await seedingStore.appendAndWait([expired])
            }
            let store = SQLiteHistoryStore(url: url, retention: invalidRetention)
            try await store.appendAndWait([sixDaysOld, old])
            try await store.appendAndWait([fresh])

            let samples = await store.samples(
                hostID: host.id,
                since: now.addingTimeInterval(-6.5 * 86_400),
                limit: 10
            )
            XCTAssertEqual(
                Set(samples.map(\.id)),
                Set([sixDaysOld.id, old.id, fresh.id]),
                "invalid retention \(invalidRetention) must use the 7-day default, not wipe recent history"
            )
            let all = await store.samples(hostID: host.id, since: .distantPast, limit: 10)
            XCTAssertFalse(
                all.contains { $0.id == expired.id },
                "the 7-day fallback must still prune an 8-day-old row for invalid retention \(invalidRetention)"
            )
        }
    }

    func testSQLiteHistoryStoreAppendRetentionPruneCheckpointsReclaimedWALFrames() async throws {
        let url = temporaryHistoryURL()
        let host = HostConfig(displayName: "Retention", address: "example.com")
        let base = Date(timeIntervalSince1970: 64_000)
        let old = PingResult.success(
            hostID: host.id,
            latency: .milliseconds(9),
            timestamp: base
        ).withHostMetadata(from: host)
        let fresh = PingResult.success(
            hostID: host.id,
            latency: .milliseconds(11),
            timestamp: base.addingTimeInterval(61)
        ).withHostMetadata(from: host)
        let store = SQLiteHistoryStore(url: url, retention: .seconds(1))

        try await store.appendAndWait([old])
        let mainBeforePrune = try Data(contentsOf: url)
        try await store.appendAndWait([fresh])
        let mainAfterPrune = try Data(contentsOf: url)
        XCTAssertNotEqual(
            mainAfterPrune,
            mainBeforePrune,
            "append-driven retention pruning should checkpoint reclaimed WAL frames into the main database"
        )
        let remaining = await store.samples(hostID: host.id, since: .distantPast, limit: 10)
        XCTAssertEqual(remaining.map(\.id), [fresh.id])
    }

    func testSQLiteHistoryStorePreservesNewFailureReasonAndMapsUnknownToUnknown() async throws {
        let url = temporaryHistoryURL()
        let host = HostConfig(displayName: "HTTPS", address: "example.com", method: .https, port: 443)
        let base = Date(timeIntervalSince1970: 53_000)
        let sample = PingResult.failure(
            hostID: host.id,
            reason: .httpError,
            timestamp: base,
            metadata: ProbeMetadata(note: "HTTP 500 response")
        ).withHostMetadata(from: host)
        let store = SQLiteHistoryStore(url: url)

        try await store.appendAndWait([sample])

        let stored = await store.samples(hostID: host.id, since: base.addingTimeInterval(-1), limit: 10)
        XCTAssertEqual(stored.first?.failureReason, .httpError)
        XCTAssertEqual(stored.first?.metadata.note, "HTTP 500 response")
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE, nil), SQLITE_OK)
        var statement: OpaquePointer?
        XCTAssertEqual(
            sqlite3_prepare_v2(db, "SELECT failure_reason FROM ping_samples WHERE id = ?;", -1, &statement, nil),
            SQLITE_OK
        )
        sqlite3_bind_text(statement, 1, sample.id.uuidString, -1, sqliteTransientForTests)
        XCTAssertEqual(sqlite3_step(statement), SQLITE_ROW)
        XCTAssertEqual(sqlite3_column_text(statement, 0).map { String(cString: $0) }, "httpError")
        sqlite3_finalize(statement)
        XCTAssertEqual(sqlite3_exec(db, "UPDATE ping_samples SET failure_reason = 'futureCase';", nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)

        let futureRow = await store.samples(hostID: host.id, since: base.addingTimeInterval(-1), limit: 10)
        XCTAssertEqual(futureRow.first?.failureReason, .unknown)
    }

    func testSQLiteHistoryStoreWeeklyDigestIgnoresNonFiniteStarlinkDropRate() async throws {
        let url = temporaryHistoryURL()
        let host = HostConfig.defaultStarlinkDish
        let endingAt = Date(timeIntervalSince1970: 51_000)
        let store = SQLiteHistoryStore(url: url, retention: .days(30))
        var telemetry = StarlinkTelemetry(state: "CONNECTED")
        telemetry.popPingDropRate = .nan
        let nanSample = PingResult.success(
            hostID: host.id,
            latency: .milliseconds(20),
            timestamp: endingAt.addingTimeInterval(-5),
            metadata: ProbeMetadata(starlink: telemetry)
        ).withHostMetadata(from: host)
        try await store.appendAndWait([nanSample])

        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
        defer { sqlite3_close(db) }
        let storedJSON = try XCTUnwrap(metadataJSON(hostID: host.id, db: db))
        XCTAssertTrue(
            storedJSON.contains("\"NaN\""),
            "the non-finite drop rate must actually be persisted as text, not sanitized away"
        )

        let inputs = await store.weeklyDigestSamples(
            hostIDs: [host.id],
            since: endingAt.addingTimeInterval(-100),
            through: endingAt
        )

        let input = try XCTUnwrap(inputs.first { $0.id == nanSample.id })
        XCTAssertNil(
            input.lossFractionOverride,
            "a non-finite drop rate stored as text must read as unknown loss, not 0.0"
        )
    }

    func testSQLiteHistoryStoreChunksWeeklyHostBindsAtConnectionVariableLimit() async throws {
        let url = temporaryHistoryURL()
        let base = Date(timeIntervalSince1970: 55_000)
        let hosts = (0..<7).map { index in
            HostConfig(displayName: "Host \(index)", address: "host-\(index).example.com")
        }
        let rows = hosts.enumerated().flatMap { index, host in
            [
                PingResult.success(
                    hostID: host.id,
                    latency: .milliseconds(Double(index + 1)),
                    timestamp: base.addingTimeInterval(Double(index % 3)),
                    networkInterface: index.isMultiple(of: 2) ? "wifi" : "cellular"
                ).withHostMetadata(from: host),
                PingResult.failure(
                    hostID: host.id,
                    reason: .timeout,
                    timestamp: base.addingTimeInterval(Double(index % 3))
                ).withHostMetadata(from: host)
            ]
        }
        let store = SQLiteHistoryStore(
            url: url,
            retention: .days(30),
            sqliteVariableNumberLimitForTesting: 5
        )
        try await store.appendAndWait(rows.reversed())

        let inputs = await store.weeklyDigestSamples(
            hostIDs: hosts.map(\.id) + [hosts[0].id, hosts[6].id],
            since: base.addingTimeInterval(-1),
            through: base.addingTimeInterval(10)
        )
        let expected = rows.sorted { lhs, rhs in
            if lhs.hostID != rhs.hostID { return lhs.hostID.uuidString < rhs.hostID.uuidString }
            if lhs.timestamp != rhs.timestamp { return lhs.timestamp < rhs.timestamp }
            return lhs.id.uuidString < rhs.id.uuidString
        }

        XCTAssertEqual(inputs.map(\.id), expected.map(\.id))
        XCTAssertEqual(inputs.count, rows.count)
    }

    func testSQLiteHistoryStoreCreatesTimestampPruneIndex() async throws {
        let url = temporaryHistoryURL()
        let host = HostConfig(displayName: "Example", address: "example.com")
        let store = SQLiteHistoryStore(url: url)

        await store.append(.success(hostID: host.id, latency: .milliseconds(10)).withHostMetadata(from: host))

        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
        defer { sqlite3_close(db) }

        var statement: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(db, "PRAGMA index_list('ping_samples');", -1, &statement, nil), SQLITE_OK)
        defer { sqlite3_finalize(statement) }

        var indexes: Set<String> = []
        while sqlite3_step(statement) == SQLITE_ROW {
            if let name = sqlite3_column_text(statement, 1) {
                indexes.insert(String(cString: name))
            }
        }

        XCTAssertTrue(indexes.contains("ping_samples_timestamp"))
    }

    func testSQLiteHistoryStoreUsesUnsyncedTimestampIndexForSyncQueue() async throws {
        let url = temporaryHistoryURL()
        let host = HostConfig(displayName: "Example", address: "example.com")
        let store = SQLiteHistoryStore(url: url)

        await store.append(.success(hostID: host.id, latency: .milliseconds(10)).withHostMetadata(from: host))

        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
        defer { sqlite3_close(db) }

        let plan = try queryPlanDetails(
            db: db,
            sql: """
            EXPLAIN QUERY PLAN
            SELECT id FROM ping_samples
            WHERE synced = 0
            ORDER BY timestamp DESC
            LIMIT 300;
            """
        )

        XCTAssertTrue(plan.contains { $0.contains("ping_samples_unsynced_time") }, plan.joined(separator: "\n"))
        XCTAssertFalse(plan.contains { $0.contains("USE TEMP B-TREE") }, plan.joined(separator: "\n"))
    }

    func testSQLiteHistoryStoreMarksSyncBatchAtomicallyWhenAnUpdateFails() async throws {
        let url = temporaryHistoryURL()
        let host = HostConfig(displayName: "Example", address: "example.com")
        let base = Date(timeIntervalSince1970: 20_000)
        let samples = (0..<3).map { offset in
            PingResult.success(
                hostID: host.id,
                latency: .milliseconds(Double(offset + 1)),
                timestamp: base.addingTimeInterval(Double(offset))
            ).withHostMetadata(from: host)
        }
        let store = SQLiteHistoryStore(url: url)
        try await store.appendAndWait(samples)
        try installFailingSyncMarkTrigger(url: url, sampleID: samples[1].id)

        do {
            try await store.markSamplesSynced(ids: samples.map(\.id))
            XCTFail("Expected the forced middle update to fail")
        } catch {}

        let unsynced = try await store.unsyncedSamples(limit: 10)
        XCTAssertEqual(Set(unsynced.map(\.id)), Set(samples.map(\.id)))
    }

    func testSQLiteHistoryStoreIgnoresDuplicateLocalIDButRemoteUpsertReplacesIt() async throws {
        let url = temporaryHistoryURL()
        let host = HostConfig(displayName: "Example", address: "example.com")
        let sampleID = UUID()
        let base = Date(timeIntervalSince1970: 25_000)
        let original = PingResult(
            id: sampleID,
            hostID: host.id,
            timestamp: base,
            latency: .milliseconds(10),
            failureReason: nil
        ).withHostMetadata(from: host)
        let localDuplicate = PingResult(
            id: sampleID,
            hostID: host.id,
            timestamp: base.addingTimeInterval(1),
            latency: .milliseconds(20),
            failureReason: nil
        ).withHostMetadata(from: host)
        let remoteReplacement = PingResult(
            id: sampleID,
            hostID: host.id,
            timestamp: base.addingTimeInterval(2),
            latency: .milliseconds(30),
            failureReason: nil
        ).withHostMetadata(from: host)
        let store = SQLiteHistoryStore(url: url)

        try await store.appendAndWait([original])
        try await store.appendAndWait([localDuplicate])

        var stored = await store.samples(hostID: host.id, since: base.addingTimeInterval(-1), limit: 10)
        XCTAssertEqual(stored.map(\.id), [sampleID])
        XCTAssertEqual(try XCTUnwrap(stored.first?.latency).milliseconds, 10, accuracy: 0.01)

        try await store.upsertRemoteSamples([remoteReplacement])

        stored = await store.samples(hostID: host.id, since: base.addingTimeInterval(-1), limit: 10)
        XCTAssertEqual(stored.map(\.id), [sampleID])
        XCTAssertEqual(try XCTUnwrap(stored.first?.latency).milliseconds, 30, accuracy: 0.01)
        let unsynced = try await store.unsyncedSamples(limit: 10)
        XCTAssertTrue(unsynced.isEmpty)
    }

    func testRemoteUpsertChunksLargeBackfillAndAdvancesRevisionPerCommittedChunk() async throws {
        let url = temporaryHistoryURL()
        let host = HostConfig(displayName: "Remote", address: "remote.example.com")
        let base = Date(timeIntervalSince1970: 30_000)
        let samples = (0..<1_205).map { offset in
            PingResult.success(
                hostID: host.id,
                latency: .milliseconds(Double(offset % 100)),
                timestamp: base.addingTimeInterval(Double(offset))
            ).withHostMetadata(from: host)
        }
        let transactions = SQLiteTransactionObservation()
        let store = SQLiteHistoryStore(
            url: url,
            remoteUpsertChunkSizeForTesting: 500,
            transactionObserverForTesting: transactions.record
        )

        try await store.upsertRemoteSamples(samples)

        let stored = await store.samples(hostID: host.id, since: base.addingTimeInterval(-1), limit: 2_000)
        XCTAssertEqual(Set(stored.map(\.id)), Set(samples.map(\.id)))
        XCTAssertEqual(
            transactions.events,
            [.beginImmediate, .commit, .beginImmediate, .commit, .beginImmediate, .commit]
        )
        let revision = await store.historyRevision()
        XCTAssertEqual(revision, 3)
    }

    func testRemoteUpsertFailureKeepsPriorChunksAndRetryConverges() async throws {
        let url = temporaryHistoryURL()
        let host = HostConfig(displayName: "Remote", address: "remote.example.com")
        let base = Date(timeIntervalSince1970: 40_000)
        let samples = (0..<1_205).map { offset in
            PingResult.success(
                hostID: host.id,
                latency: .milliseconds(Double(offset % 100)),
                timestamp: base.addingTimeInterval(Double(offset))
            ).withHostMetadata(from: host)
        }
        let failedTransactions = SQLiteTransactionObservation()
        let failingStore = SQLiteHistoryStore(
            url: url,
            remoteUpsertChunkSizeForTesting: 500,
            failingRemoteUpsertChunkForTesting: 1,
            transactionObserverForTesting: failedTransactions.record
        )

        do {
            try await failingStore.upsertRemoteSamples(samples)
            XCTFail("Expected the second remote-upsert chunk to fail")
        } catch {}

        var stored = await failingStore.samples(hostID: host.id, since: base.addingTimeInterval(-1), limit: 2_000)
        XCTAssertEqual(Set(stored.map(\.id)), Set(samples.prefix(500).map(\.id)))
        XCTAssertEqual(failedTransactions.events, [.beginImmediate, .commit])
        let failedRevision = await failingStore.historyRevision()
        XCTAssertEqual(failedRevision, 1)

        let retryTransactions = SQLiteTransactionObservation()
        let retryStore = SQLiteHistoryStore(
            url: url,
            remoteUpsertChunkSizeForTesting: 500,
            transactionObserverForTesting: retryTransactions.record
        )
        try await retryStore.upsertRemoteSamples(samples)

        stored = await retryStore.samples(hostID: host.id, since: base.addingTimeInterval(-1), limit: 2_000)
        XCTAssertEqual(Set(stored.map(\.id)), Set(samples.map(\.id)))
        XCTAssertEqual(retryTransactions.events.count, 6)
        let retryRevision = await retryStore.historyRevision()
        XCTAssertEqual(retryRevision, 3)
    }

    func testSQLiteHistoryStoreSkipsDuplicateWithoutRollingBackFreshRows() async throws {
        let url = temporaryHistoryURL()
        let host = HostConfig(displayName: "Example", address: "example.com")
        let base = Date(timeIntervalSince1970: 26_000)
        let original = PingResult.success(
            hostID: host.id,
            latency: .milliseconds(10),
            timestamp: base
        ).withHostMetadata(from: host)
        let fresh = PingResult.success(
            hostID: host.id,
            latency: .milliseconds(20),
            timestamp: base.addingTimeInterval(1)
        ).withHostMetadata(from: host)
        let duplicate = PingResult(
            id: original.id,
            hostID: host.id,
            timestamp: base.addingTimeInterval(2),
            latency: .milliseconds(30),
            failureReason: nil
        ).withHostMetadata(from: host)
        let store = SQLiteHistoryStore(url: url)
        try await store.appendAndWait([original])

        try await store.appendAndWait([duplicate, fresh])

        let stored = await store.samples(hostID: host.id, since: base.addingTimeInterval(-1), limit: 10)
        XCTAssertEqual(Set(stored.map(\.id)), Set([original.id, fresh.id]))
        XCTAssertEqual(stored.first(where: { $0.id == original.id })?.latency?.milliseconds, 10)
    }

    func testIgnoredFutureDuplicateDoesNotAdvanceRetentionPruneAnchor() async throws {
        let url = temporaryHistoryURL()
        let host = HostConfig(displayName: "Example", address: "example.com")
        let now = Date()
        let original = PingResult.success(
            hostID: host.id,
            latency: .milliseconds(10),
            timestamp: now.addingTimeInterval(-90)
        ).withHostMetadata(from: host)
        let futureDuplicate = PingResult(
            id: original.id,
            hostID: host.id,
            timestamp: now.addingTimeInterval(86_400),
            latency: .milliseconds(20),
            failureReason: nil
        ).withHostMetadata(from: host)
        let store = SQLiteHistoryStore(url: url, retention: .seconds(60))
        try await store.appendAndWait([original])

        try await store.appendAndWait([futureDuplicate])

        let stored = await store.samples(hostID: host.id, since: .distantPast, limit: 10)
        XCTAssertEqual(stored.map(\.id), [original.id])
    }

    func testLocalAppendRetentionFailureRollsBackAndCanBeRetried() async throws {
        let url = temporaryHistoryURL()
        let host = HostConfig(displayName: "Example", address: "example.com")
        let base = Date()
        let expired = PingResult.success(
            hostID: host.id,
            latency: .milliseconds(5),
            timestamp: base.addingTimeInterval(-120)
        ).withHostMetadata(from: host)
        let candidate = PingResult.success(
            hostID: host.id,
            latency: .milliseconds(10),
            timestamp: base
        ).withHostMetadata(from: host)
        let later = PingResult.success(
            hostID: host.id,
            latency: .milliseconds(15),
            timestamp: base.addingTimeInterval(1)
        ).withHostMetadata(from: host)
        let transactions = SQLiteTransactionObservation()
        let store = SQLiteHistoryStore(
            url: url,
            retention: .seconds(60),
            transactionObserverForTesting: transactions.record
        )
        _ = await store.samples(hostID: host.id, since: .distantPast, limit: 10)
        try insertRawHistorySample(expired, url: url)
        try installFailingHistoryPruneTrigger(url: url)

        var appendFailed = false
        do {
            try await store.appendAndWait([candidate])
        } catch {
            appendFailed = true
        }

        XCTAssertTrue(appendFailed)
        XCTAssertEqual(transactions.events, [.beginImmediate, .rollback])
        var revision = await store.historyRevision()
        XCTAssertEqual(revision, 0)
        var stored = await store.samples(hostID: host.id, since: .distantPast, limit: 10)
        XCTAssertEqual(stored.map(\.id), [expired.id])

        try removeFailingHistoryPruneTrigger(url: url)
        try await store.appendAndWait([candidate])

        XCTAssertEqual(transactions.events, [.beginImmediate, .rollback, .beginImmediate, .commit])
        revision = await store.historyRevision()
        XCTAssertEqual(revision, 1)
        stored = await store.samples(hostID: host.id, since: .distantPast, limit: 10)
        XCTAssertEqual(stored.map(\.id), [candidate.id])

        try await store.appendAndWait([later])

        XCTAssertEqual(
            transactions.events,
            [.beginImmediate, .rollback, .beginImmediate, .commit, .beginImmediate, .commit]
        )
        revision = await store.historyRevision()
        XCTAssertEqual(revision, 2)
        stored = await store.samples(hostID: host.id, since: .distantPast, limit: 10)
        XCTAssertEqual(Set(stored.map(\.id)), Set([candidate.id, later.id]))
    }

    func testRuntimeWritesIngestedResultsToHistoryStore() async throws {
        let host = HostConfig(displayName: "Example", address: "example.com")
        let history = RecordingHistoryStore()
        let runtime = PingRuntime(
            hostStore: HostStore(defaultHosts: [host]),
            scheduler: MeasurementScheduler(probeFactory: NoopProbeFactory()),
            historyStore: history
        )

        await runtime.ingest(.success(hostID: host.id, latency: .milliseconds(19)).withHostMetadata(from: host))

        let recorded = await history.waitForSamples(count: 1)
        XCTAssertEqual(recorded.first?.hostID, host.id)
        XCTAssertEqual(try XCTUnwrap(recorded.first?.latency).milliseconds, 19, accuracy: 0.01)
    }

    func testHistoryWriteBufferFlushNowReturnsAfterPersistentFailure() async {
        let host = HostConfig(displayName: "Example", address: "example.com")
        let history = FailingHistoryStore()
        let buffer = HistoryWriteBuffer(
            store: history,
            maxBatchSize: 10,
            flushDelay: .seconds(60)
        )
        await buffer.append(.success(hostID: host.id, latency: .milliseconds(19)).withHostMetadata(from: host))

        let flushed = expectation(description: "Forced history flush returned")
        Task {
            await buffer.flushNow()
            flushed.fulfill()
        }

        await fulfillment(of: [flushed], timeout: 1.0)
        let appendAttemptCount = await history.appendAttemptCount
        XCTAssertEqual(appendAttemptCount, 1)
        await buffer.discardPending()
    }

    func testHistoryWriteBufferFlushesPendingSamplesInOneStoreBatch() async {
        let host = HostConfig(displayName: "Example", address: "example.com")
        let history = BatchRecordingHistoryStore()
        let buffer = HistoryWriteBuffer(
            store: history,
            maxBatchSize: 10,
            flushDelay: .seconds(60)
        )
        let samples = (0..<6).map { offset in
            PingResult.success(
                hostID: host.id,
                latency: .milliseconds(Double(offset + 1))
            ).withHostMetadata(from: host)
        }
        for sample in samples {
            await buffer.append(sample)
        }

        await buffer.flushNow()

        let batches = await history.recordedBatches()
        XCTAssertEqual(batches.map { $0.map(\.id) }, [samples.map(\.id)])
    }

    func testHistoryWriteBufferSkipsDuplicateAndContinuesWithFreshRow() async throws {
        let url = temporaryHistoryURL()
        let host = HostConfig(displayName: "Example", address: "example.com")
        let base = Date(timeIntervalSince1970: 26_500)
        let original = PingResult.success(
            hostID: host.id,
            latency: .milliseconds(10),
            timestamp: base
        ).withHostMetadata(from: host)
        let duplicate = PingResult(
            id: original.id,
            hostID: host.id,
            timestamp: base.addingTimeInterval(1),
            latency: .milliseconds(20),
            failureReason: nil
        ).withHostMetadata(from: host)
        let fresh = PingResult.success(
            hostID: host.id,
            latency: .milliseconds(30),
            timestamp: base.addingTimeInterval(2)
        ).withHostMetadata(from: host)
        let store = SQLiteHistoryStore(url: url)
        try await store.appendAndWait([original])
        let buffer = HistoryWriteBuffer(store: store, maxBatchSize: 10, flushDelay: .seconds(60))
        await buffer.append(duplicate)
        await buffer.append(fresh)

        await buffer.flushNow()
        await buffer.flushNow()

        let stored = await store.samples(hostID: host.id, since: base.addingTimeInterval(-1), limit: 10)
        let diagnostics = await buffer.diagnosticsForTesting()
        XCTAssertEqual(Set(stored.map(\.id)), Set([original.id, fresh.id]))
        XCTAssertEqual(stored.first(where: { $0.id == original.id })?.latency?.milliseconds, 10)
        XCTAssertEqual(diagnostics.pendingCount, 0)
        XCTAssertEqual(diagnostics.consecutiveFailureCount, 0)
    }

    func testHistoryWriteBufferFlushUsesOneSQLiteTransactionForOneBatch() async throws {
        let url = temporaryHistoryURL()
        let host = HostConfig(displayName: "Example", address: "example.com")
        let base = Date()
        let transactions = SQLiteTransactionObservation()
        let store = SQLiteHistoryStore(
            url: url,
            retention: .seconds(60),
            transactionObserverForTesting: transactions.record
        )
        let buffer = HistoryWriteBuffer(
            store: store,
            maxBatchSize: 10,
            flushDelay: .seconds(60)
        )
        let expired = PingResult.success(
            hostID: host.id,
            latency: .milliseconds(1),
            timestamp: base.addingTimeInterval(-120)
        ).withHostMetadata(from: host)
        let retained = (0..<5).map { offset in
            PingResult.success(
                hostID: host.id,
                latency: .milliseconds(Double(offset + 2)),
                timestamp: base.addingTimeInterval(Double(offset))
            ).withHostMetadata(from: host)
        }
        let samples = [expired] + retained
        for sample in samples {
            await buffer.append(sample)
        }

        await buffer.flushNow()

        XCTAssertEqual(transactions.events, [.beginImmediate, .commit])
        let persisted = await store.samples(hostID: host.id, since: .distantPast, limit: 10)
        XCTAssertEqual(
            persisted.map(\.id).sorted { $0.uuidString < $1.uuidString },
            samples.map(\.id).sorted { $0.uuidString < $1.uuidString }
        )
    }

    func testBoundedBufferDropsOldestAndCountsOverflow() {
        var buffer = BoundedBuffer<Int>(capacity: 3)

        XCTAssertEqual(buffer.append(1), 0)
        XCTAssertEqual(buffer.append(2), 0)
        XCTAssertEqual(buffer.append(3), 0)
        XCTAssertEqual(buffer.append(4), 1)
        XCTAssertEqual(buffer.append(5), 1)

        XCTAssertEqual(buffer.count, 3)
        XCTAssertEqual(buffer.droppedCount, 2)
        XCTAssertEqual(buffer.popPrefix(2), [3, 4])
        XCTAssertEqual(buffer.popPrefix(10), [5])
        XCTAssertTrue(buffer.isEmpty)
    }

    func testBoundedBufferPopPrefixPreservesWrappedRemainderOrder() {
        var buffer = BoundedBuffer<Int>(capacity: 4)
        for value in 1...6 {
            buffer.append(value)
        }

        XCTAssertEqual(buffer.elements, [3, 4, 5, 6])
        XCTAssertEqual(buffer.popPrefix(2), [3, 4])
        XCTAssertEqual(buffer.elements, [5, 6])
        XCTAssertEqual(buffer.append(7), 0)
        XCTAssertEqual(buffer.append(8), 0)
        XCTAssertEqual(buffer.append(9), 1)
        XCTAssertEqual(buffer.elements, [6, 7, 8, 9])
        XCTAssertEqual(buffer.droppedCount, 3)
    }

    func testBoundedBufferSuffixWhileReturnsContiguousTailInOrder() {
        var buffer = BoundedBuffer<Int>(capacity: 5)
        for value in 1...5 {
            buffer.append(value)
        }

        XCTAssertEqual(buffer.suffix { $0 >= 3 }, [3, 4, 5])
        XCTAssertEqual(buffer.suffix { $0 >= 4 }, [4, 5])
        XCTAssertEqual(buffer.suffix { $0 > 5 }, [])
    }

    func testBoundedBufferSuffixWhileHandlesWrappedStorage() {
        var buffer = BoundedBuffer<Int>(capacity: 4)
        for value in 1...7 {
            buffer.append(value)
        }

        XCTAssertEqual(buffer.elements, [4, 5, 6, 7])
        XCTAssertEqual(buffer.suffix { $0 >= 5 }, [5, 6, 7])
        XCTAssertEqual(buffer.suffix { $0 >= 4 }, [4, 5, 6, 7])
        XCTAssertEqual(buffer.suffix { $0 >= 6 }, [6, 7])
    }

    func testBoundedBufferPrependRestoresWrappedPrefixWithoutReordering() {
        var buffer = BoundedBuffer<Int>(capacity: 4)
        for value in 1...6 {
            buffer.append(value)
        }
        XCTAssertEqual(buffer.popPrefix(2), [3, 4])

        buffer.prepend(contentsOf: [3, 4])

        XCTAssertEqual(buffer.elements, [3, 4, 5, 6])
        XCTAssertEqual(buffer.droppedCount, 2)
    }

    func testBoundedBufferPrependDropsTailWhenOverCapacity() {
        var buffer = BoundedBuffer<Int>(capacity: 4)
        for value in 1...6 {
            buffer.append(value)
        }
        XCTAssertEqual(buffer.popPrefix(1), [3])

        buffer.prepend(contentsOf: [1, 2, 3])

        XCTAssertEqual(buffer.elements, [1, 2, 3, 4])
        XCTAssertEqual(buffer.droppedCount, 4)
    }

    func testBoundedBufferCodableAndEqualityIncludeDroppedCount() throws {
        var dropped = BoundedBuffer<Int>(capacity: 2)
        dropped.append(1)
        dropped.append(2)
        dropped.append(3)

        var sameElementsWithoutDrop = BoundedBuffer(elements: [2, 3], capacity: 2)
        XCTAssertNotEqual(dropped, sameElementsWithoutDrop)
        sameElementsWithoutDrop.append(4)
        XCTAssertEqual(sameElementsWithoutDrop.droppedCount, 1)

        let encoded = try JSONEncoder().encode(dropped)
        let decoded = try JSONDecoder().decode(BoundedBuffer<Int>.self, from: encoded)

        XCTAssertEqual(decoded, dropped)
        XCTAssertEqual(decoded.droppedCount, 1)
    }

    func testBoundedBufferDecodesLegacyPayloadWithoutDroppedCount() throws {
        let data = Data(#"{"capacity":2,"elements":[1,2]}"#.utf8)

        let decoded = try JSONDecoder().decode(BoundedBuffer<Int>.self, from: data)

        XCTAssertEqual(decoded.elements, [1, 2])
        XCTAssertEqual(decoded.droppedCount, 0)
    }

    func testTextExportKeepsUnicodeLineSeparatorsAndLiteralEscapesOnOneLine() {
        let host = HostConfig(
            displayName: "a\\nb\u{0085}c\u{2028}d\u{2029}e\u{000B}f\u{000C}g\r\nh\ri",
            address: "example.com"
        )
        let text = HistoryExporter.text(samples: [], host: host)
        XCTAssertEqual(text.split(whereSeparator: \.isNewline)[1], "Host: a\\\\nb\\nc\\nd\\ne\\nf\\ng\\nh\\ri")
    }

    func testHistoryExporterHandlesLatencyOutsideIntegerMillisecondRange() {
        let host = HostConfig.defaultInternet
        for seconds in [Int64.min, Int64.max] {
            let sample = PingResult.success(hostID: host.id, latency: .seconds(seconds))
            let csv = HistoryExporter.csv(samples: [sample], host: host)
            let text = HistoryExporter.text(samples: [sample], host: host)
            let expected = String(format: "%.0f", Double(seconds) * 1_000)
            XCTAssertTrue(csv.contains(",OK,\(expected),"))
            XCTAssertTrue(text.contains("  \(expected)ms  OK"))
        }
    }

    func testHistoryExporterFormatsCSVJSONAndText() throws {
        let host = HostConfig(displayName: "Comma, Host", address: "example.com")
        let samples = [
            PingResult.success(
                hostID: host.id,
                latency: .milliseconds(18.4),
                timestamp: Date(timeIntervalSince1970: 1_000),
                metadata: ProbeMetadata(note: "fresh")
            ).withHostMetadata(from: host),
            PingResult.failure(
                hostID: host.id,
                reason: .timeout,
                timestamp: Date(timeIntervalSince1970: 1_001),
                metadata: ProbeMetadata(note: "late")
            ).withHostMetadata(from: host)
        ]

        let csv = HistoryExporter.csv(samples: samples, host: host)
        XCTAssertTrue(csv.contains("\"Comma, Host\""))
        XCTAssertTrue(csv.contains(",OK,18,,fresh"))
        XCTAssertTrue(csv.contains(",Failed,,timeout,late"))

        let starlinkCSV = HistoryExporter.csv(
            samples: [
                PingResult.success(
                    hostID: host.id,
                    latency: .milliseconds(41),
                    timestamp: Date(timeIntervalSince1970: 1_002),
                    metadata: ProbeMetadata(
                        note: "state=CONNECTED",
                        starlink: StarlinkTelemetry(state: "CONNECTED", popPingDropRate: 0.12, downlinkThroughputBps: 80_000_000)
                    )
                ).withHostMetadata(from: host)
            ],
            host: host
        )
        XCTAssertTrue(starlinkCSV.contains("starlink_state,starlink_drop_rate"))
        XCTAssertTrue(starlinkCSV.contains(",state=CONNECTED,CONNECTED,0.12,80000000.0"))

        let jsonData = try HistoryExporter.data(samples: samples, host: host, format: .json)
        let json = try XCTUnwrap(String(data: jsonData, encoding: .utf8))
        XCTAssertTrue(json.contains("\"displayName\" : \"Comma, Host\""))
        XCTAssertTrue(json.contains("\"failureReason\" : \"timeout\""))

        let text = HistoryExporter.text(samples: samples, host: host)
        XCTAssertTrue(text.contains("PingScope History"))
        XCTAssertTrue(text.contains("18ms  OK"))
        XCTAssertTrue(text.contains("Timed out  Failed"))
    }

    func testStreamingTextExportReportsActualRowsForEmptyAndFilteredRanges() async throws {
        let store = SQLiteHistoryStore(url: temporaryHistoryURL())
        let host = HostConfig.defaultInternet
        let now = Date()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        try await store.appendAndWait([
            .success(hostID: host.id, latency: .milliseconds(1), timestamp: now),
            .failure(hostID: host.id, reason: .timeout, timestamp: now.addingTimeInterval(-10)),
            .failure(hostID: UUID(), reason: .timeout, timestamp: now)
        ])
        for limit in [0, 1, 3] {
            let count = try await store.exportSamples(
                host: host, since: now.addingTimeInterval(-11), format: .text, to: url, limit: limit
            )
            let text = try String(contentsOf: url, encoding: .utf8)
            XCTAssertEqual(count, min(limit, 2))
            let header = try XCTUnwrap(text.components(separatedBy: "\n\n").first)
            XCTAssertEqual(header.components(separatedBy: "\n").last?.trimmingCharacters(in: .whitespaces), "Samples: \(count)")
        }
        for (offset, expected) in [(1, 0), (-1, 1), (-11, 2)] {
            let count = try await store.exportSamples(
                host: host, since: now.addingTimeInterval(Double(offset)), format: .text, to: url
            )
            let text = try String(contentsOf: url, encoding: .utf8)
            XCTAssertEqual(count, expected)
            let header = try XCTUnwrap(text.components(separatedBy: "\n\n").first)
            XCTAssertEqual(header.components(separatedBy: "\n").last?.trimmingCharacters(in: .whitespaces), "Samples: \(expected)")
            XCTAssertFalse(text.contains("Samples: Unknown"))
        }
    }

    func testSQLiteJSONExportKeepsTelemetryWhenStoredFloatsAreNonFinite() async throws {
        let store = SQLiteHistoryStore(url: temporaryHistoryURL())
        let host = HostConfig(displayName: "Starlink", address: "dish.example")
        let now = Date()
        let samples = [Double.nan, .infinity, -.infinity].enumerated().map { index, loss in
            var telemetry = StarlinkTelemetry(state: "CONNECTED", downlinkThroughputBps: 80_000_000)
            telemetry.popPingDropRate = loss
            return PingResult.success(
                hostID: host.id,
                latency: .milliseconds(20),
                timestamp: now.addingTimeInterval(Double(index)),
                metadata: ProbeMetadata(starlink: telemetry)
            )
        }
        try await store.appendAndWait(samples)
        let readback = await store.samples(hostID: host.id, since: now, limit: 10)
        let destination = FileManager.default.temporaryDirectory.appendingPathComponent("telemetry-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: destination) }
        let count = try await store.exportSamples(host: host, since: now, format: .json, to: destination)
        XCTAssertEqual(count, samples.count)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        for data in [
            try Data(contentsOf: destination),
            try HistoryExporter.data(samples: readback, host: host, format: .json)
        ] {
            let exported = try decoder.decode(HistoryExportDocumentProbe.self, from: data)
            XCTAssertEqual(exported.samples.map(\.id), samples.map(\.id))
            for sample in exported.samples {
                let telemetry = try XCTUnwrap(sample.metadata.starlink)
                XCTAssertNil(telemetry.popPingDropRate)
                XCTAssertEqual(telemetry.downlinkThroughputBps, 80_000_000)
                XCTAssertEqual(telemetry.state, "CONNECTED")
            }
        }
    }

    func testHistoryExporterJSONPreservesLegacyInterfaceAcrossAllWriters() async throws {
        let host = HostConfig(displayName: "Legacy history", address: "example.com")
        let since = Date(timeIntervalSince1970: 2_000)
        let cases: [(top: String?, legacy: String?, expected: String?)] = [
            (nil, "wifi", "wifi"),
            ("cellular", "wifi", "cellular"),
            (nil, nil, nil),
            (nil, "en0", "other")
        ]
        let samples = try cases.enumerated().map { index, fixture in
            let location = try XCTUnwrap(SampleLocation(
                latitude: 37.7749,
                longitude: -122.4194,
                networkName: "Legacy network",
                networkInterface: fixture.legacy
            ))
            return PingResult.success(
                hostID: host.id,
                latency: .milliseconds(12),
                timestamp: since.addingTimeInterval(Double(index)),
                location: location,
                networkInterface: fixture.top,
                networkName: "Current network",
                isVPN: index == 0
            ).withHostMetadata(from: host)
        }
        let store = SQLiteHistoryStore(url: temporaryHistoryURL())
        try await store.appendAndWait(samples)
        let readback = await store.samples(hostID: host.id, since: since, limit: 10)
        XCTAssertEqual(readback.map(\.networkInterface), cases.map(\.top))
        XCTAssertEqual(readback.first?.location?.networkInterface, "wifi")

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let fileURL = directory.appendingPathComponent("array.json")
        let streamingURL = directory.appendingPathComponent("sqlite.json")
        try HistoryExporter.write(samples: readback, host: host, format: .json, to: fileURL)
        let count = try await store.exportSamples(host: host, since: since, format: .json, to: streamingURL)
        XCTAssertEqual(count, samples.count)

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let exports = [
            ("memory", try HistoryExporter.data(samples: readback, host: host, format: .json)),
            ("file", try Data(contentsOf: fileURL)),
            ("sqlite", try Data(contentsOf: streamingURL))
        ]
        for (writer, data) in exports {
            let exported = try decoder.decode(HistoryExportDocumentProbe.self, from: data)
            XCTAssertEqual(exported.samples.map(\.id), samples.map(\.id), writer)
            XCTAssertEqual(exported.samples.map(\.networkInterface), cases.map(\.expected), writer)
            XCTAssertEqual(exported.samples.map(\.isVPN), samples.map(\.isVPN), writer)
            XCTAssertTrue(exported.samples.allSatisfy { $0.location == nil && $0.networkName == nil }, writer)
            let json = String(decoding: data, as: UTF8.self)
            XCTAssertFalse(json.contains("\"location\""), writer)
            XCTAssertFalse(json.contains("Legacy network"), writer)
            XCTAssertFalse(json.contains("Current network"), writer)
        }
    }

    func testHistoryExporterJSONStripsLocationAndSSIDButKeepsNormalizedInterfaceAndVPN() throws {
        let host = HostConfig(displayName: "Host", address: "example.com")
        let location = SampleLocation(latitude: 37.7749, longitude: -122.4194, horizontalAccuracy: 10, networkName: "HomeWiFi", networkInterface: "en0")
        let sample = PingResult.success(
            hostID: host.id,
            latency: .milliseconds(12),
            timestamp: Date(timeIntervalSince1970: 2_000),
            location: location,
            networkInterface: "wifi",
            networkName: "HomeWiFi",
            isVPN: true
        ).withHostMetadata(from: host)

        let assertRedacted: (String) -> Void = { json in
            XCTAssertFalse(json.contains("37.7749"), "JSON export must not leak precise latitude")
            XCTAssertFalse(json.contains("-122.4194"), "JSON export must not leak precise longitude")
            XCTAssertFalse(json.contains("HomeWiFi"), "JSON export must not leak SSID")
            // By design the normalized interface category and VPN flag are
            // kept: they are coarse labels, not raw interface names.
            XCTAssertTrue(json.contains("\"networkInterface\" : \"wifi\""))
            XCTAssertTrue(json.contains("\"isVPN\" : true"))
            XCTAssertTrue(json.contains("\"latency\""))
        }

        let jsonData = try HistoryExporter.data(samples: [sample], host: host, format: .json)
        assertRedacted(try XCTUnwrap(String(data: jsonData, encoding: .utf8)))

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let regularURL = directory.appendingPathComponent("regular.json")
        try HistoryExporter.write(samples: [sample], host: host, format: .json, to: regularURL)
        assertRedacted(try XCTUnwrap(String(data: Data(contentsOf: regularURL), encoding: .utf8)))

        let streamingURL = directory.appendingPathComponent("streaming.json")
        let count = try HistoryExporter.writeStreaming(
            host: host,
            format: .json,
            sampleCount: 1,
            to: streamingURL
        ) { writer in
            try writer.write(sample)
            return 1
        }
        XCTAssertEqual(count, 1)
        assertRedacted(try XCTUnwrap(String(data: Data(contentsOf: streamingURL), encoding: .utf8)))
    }

    func testHistoryExporterEscapesCSVFormulaCellsWithLeadingWhitespaceAndKeepsNumbers() {
        let host = HostConfig(displayName: "Host", address: "example.com")
        let samples = [
            PingResult.success(
                hostID: host.id,
                latency: .milliseconds(-12),
                timestamp: Date(timeIntervalSince1970: 1_000),
                metadata: ProbeMetadata(note: " =cmd")
            ).withHostMetadata(from: host),
            PingResult.failure(
                hostID: host.id,
                reason: .timeout,
                timestamp: Date(timeIntervalSince1970: 1_001),
                metadata: ProbeMetadata(note: "\u{FEFF}@x")
            ).withHostMetadata(from: host),
            PingResult.failure(
                hostID: host.id,
                reason: .timeout,
                timestamp: Date(timeIntervalSince1970: 1_002),
                metadata: ProbeMetadata(note: "\tfoo")
            ).withHostMetadata(from: host),
            PingResult.failure(
                hostID: host.id,
                reason: .timeout,
                timestamp: Date(timeIntervalSince1970: 1_003),
                metadata: ProbeMetadata(note: "\rbar")
            ).withHostMetadata(from: host),
            PingResult.failure(
                hostID: host.id,
                reason: .timeout,
                timestamp: Date(timeIntervalSince1970: 1_004),
                metadata: ProbeMetadata(note: "-inf")
            ).withHostMetadata(from: host),
            PingResult.failure(
                hostID: host.id,
                reason: .timeout,
                timestamp: Date(timeIntervalSince1970: 1_005),
                metadata: ProbeMetadata(note: "-0x1p3")
            ).withHostMetadata(from: host),
            PingResult.failure(
                hostID: host.id,
                reason: .timeout,
                timestamp: Date(timeIntervalSince1970: 1_006),
                metadata: ProbeMetadata(note: "\n=cmd")
            ).withHostMetadata(from: host),
            PingResult.failure(
                hostID: host.id,
                reason: .timeout,
                timestamp: Date(timeIntervalSince1970: 1_007),
                metadata: ProbeMetadata(note: "peer\r\nerror")
            ).withHostMetadata(from: host)
        ]

        let csv = HistoryExporter.csv(samples: samples, host: host)

        // Leading space before a formula must still be neutralized; negative
        // numbers must stay plain numbers (no leading apostrophe).
        XCTAssertTrue(csv.contains(",' =cmd,"))
        XCTAssertTrue(csv.contains(",'\u{FEFF}@x,"))
        XCTAssertTrue(csv.contains("'\tfoo"), "a cell starting with tab must be formula-escaped")
        XCTAssertTrue(csv.contains("\"'\rbar\""), "a cell starting with CR must be formula-escaped and quoted")
        XCTAssertTrue(csv.contains("'-inf,"), "Double-accepted non-decimal spellings must still be escaped")
        XCTAssertTrue(csv.contains("'-0x1p3,"), "hex-float spellings must still be escaped")
        XCTAssertTrue(csv.contains("\"'\n=cmd\""), "a leading newline before a formula must be escaped and quoted")
        XCTAssertTrue(
            csv.contains(",\"peer\r\nerror\","),
            "an embedded CRLF pair must be quoted as one CSV field"
        )
        XCTAssertTrue(csv.contains(",-12,"))
        XCTAssertFalse(csv.contains("'-12"))
    }

    func testCSVQuotesCommaFollowedByCombiningMark() {
        let host = HostConfig(displayName: "Future", address: "future.example")
        let sample = PingResult(
            id: UUID(),
            hostID: host.id,
            address: host.address,
            method: .tcp,
            port: 443,
            timestamp: Date(timeIntervalSince1970: 1_480),
            latency: .milliseconds(5),
            failureReason: nil,
            preservedForeignMethodRawValue: "next,\u{0301}mode"
        )
        let csv = HistoryExporter.csv(samples: [sample], host: host)
        XCTAssertTrue(
            csv.contains("\"next,\u{0301}mode\""),
            "a comma followed by a combining mark is still a field separator and must be quoted: \(csv)"
        )
    }

    func testSQLiteAndExportsPreserveRemoteUnknownMethodRawValue() async throws {
        let url = temporaryHistoryURL()
        let host = HostConfig(displayName: "Future", address: "future.example", method: .tcp, port: 443)
        let sample = PingResult(
            id: UUID(),
            hostID: host.id,
            address: host.address,
            method: .tcp,
            port: 443,
            timestamp: Date(timeIntervalSince1970: 1_500),
            latency: nil,
            failureReason: .unknown,
            preservedForeignMethodRawValue: "quicProbe",
            preservedForeignFailureReasonRawValue: "exploded"
        )
        let store = SQLiteHistoryStore(url: url, retention: .days(30))
        try await store.upsertRemoteSamples([sample])

        let loadedSamples = await store.samples(hostID: host.id, since: .distantPast, limit: 10)
        let loaded = try XCTUnwrap(loadedSamples.first)
        XCTAssertEqual(loaded.method, .tcp)
        XCTAssertEqual(loaded.preservedForeignMethodRawValue, "quicProbe")
        XCTAssertEqual(loaded.methodRawValue, "quicProbe")
        XCTAssertEqual(loaded.failureReason, .unknown)
        XCTAssertEqual(loaded.preservedForeignFailureReasonRawValue, "exploded")
        XCTAssertEqual(loaded.failureReasonRawValue, "exploded")

        let csv = HistoryExporter.csv(samples: [loaded], host: host)
        XCTAssertTrue(csv.contains(",quicProbe,"), csv)
        XCTAssertTrue(csv.contains(",exploded,"), csv)
        var futureHostObject = try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(host)) as? [String: Any]
        )
        futureHostObject["method"] = "quicProbe"
        let foreignHost = try JSONDecoder().decode(
            HostConfig.self,
            from: JSONSerialization.data(withJSONObject: futureHostObject)
        )
        let text = HistoryExporter.text(samples: [loaded], host: foreignHost)
        XCTAssertTrue(
            text.contains("Method: quicProbe\n"),
            "text export header must preserve the newer build's raw method spelling: \(text)"
        )
        var multilineMethodObject = futureHostObject
        multilineMethodObject["method"] = "quic\nProbe"
        let multilineHost = try JSONDecoder().decode(
            HostConfig.self,
            from: JSONSerialization.data(withJSONObject: multilineMethodObject)
        )
        let multilineText = HistoryExporter.text(samples: [loaded], host: multilineHost)
        XCTAssertTrue(multilineText.contains("Method: quic\\nProbe\n"), multilineText)
        XCTAssertFalse(multilineText.contains("Method: quic\nProbe\n"), "embedded method line breaks must stay on the header line")
        let json = try XCTUnwrap(
            String(data: HistoryExporter.data(samples: [loaded], host: host, format: .json), encoding: .utf8)
        )
        XCTAssertTrue(json.contains("\"quicProbe\""), json)
        XCTAssertTrue(json.contains("\"exploded\""), json)
    }

    func testSQLitePreservesEmbeddedNULsInRawMethodAndFailureReason() async throws {
        let url = temporaryHistoryURL()
        let host = HostConfig(displayName: "Future", address: "future.example")
        let sample = PingResult(
            id: UUID(),
            hostID: host.id,
            address: host.address,
            method: .tcp,
            port: 443,
            timestamp: Date(timeIntervalSince1970: 1_550),
            latency: nil,
            failureReason: .unknown,
            preservedForeignMethodRawValue: "quic\u{0}v2",
            preservedForeignFailureReasonRawValue: "err\u{0}or"
        )
        let store = SQLiteHistoryStore(url: url, retention: .days(30))
        try await store.upsertRemoteSamples([sample])

        let loadedSamples = await store.samples(hostID: host.id, since: .distantPast, limit: 10)
        let loaded = try XCTUnwrap(loadedSamples.first)
        XCTAssertEqual(loaded.methodRawValue, "quic\u{0}v2")
        XCTAssertEqual(loaded.failureReasonRawValue, "err\u{0}or")
    }

    func testHistoryExporterPreservesFailureReasonForCSVAndJSON() throws {
        let host = HostConfig(displayName: "HTTPS", address: "example.com", method: .https, port: 443)
        let sample = PingResult.failure(
            hostID: host.id,
            reason: .httpError,
            timestamp: Date(timeIntervalSince1970: 1_400),
            metadata: ProbeMetadata(note: "HTTP 500 response")
        ).withHostMetadata(from: host)

        let csv = HistoryExporter.csv(samples: [sample], host: host)
        XCTAssertTrue(csv.contains(",Failed,,httpError,HTTP 500 response,"))
        XCTAssertFalse(csv.contains(",unknown,"))

        let jsonData = try HistoryExporter.data(samples: [sample], host: host, format: .json)
        let json = try XCTUnwrap(String(data: jsonData, encoding: .utf8))
        XCTAssertTrue(json.contains("\"failureReason\" : \"httpError\""))
        XCTAssertTrue(json.contains("HTTP 500 response"))
        XCTAssertFalse(json.contains("\"unknown\""))
    }

    func testHistoryExporterEscapesCSVFormulaCells() {
        let host = HostConfig(displayName: "=HYPERLINK(\"https://example.com\")", address: "example.com")
        let sample = PingResult.success(
            hostID: host.id,
            latency: .milliseconds(18),
            timestamp: Date(timeIntervalSince1970: 1_000),
            metadata: ProbeMetadata(note: "@cmd")
        ).withHostMetadata(from: host)

        let csv = HistoryExporter.csv(samples: [sample], host: host)

        XCTAssertTrue(csv.contains("\"'=HYPERLINK(\"\"https://example.com\"\")\""))
        XCTAssertTrue(csv.contains(",'@cmd,"))
    }

    func testHistoryExporterPreservesEscapingForLeadingTabAndCarriageReturn() {
        let host = HostConfig(displayName: "Host", address: "example.com")
        for note in ["\tordinary text", "\rordinary text", "\r\nordinary text", "\t", "\r"] {
            let sample = PingResult.success(
                hostID: host.id, latency: .milliseconds(1), metadata: ProbeMetadata(note: note)
            ).withHostMetadata(from: host)
            XCTAssertTrue(HistoryExporter.csv(samples: [sample], host: host).contains("'\(note)"))
        }
    }

    func testHistoryExporterEscapesFormulaCellsAfterNewlinesAndUnicodeWhitespace() {
        let fixtures: [(text: String, cell: String)] = [
            ("\n=1", "\"'\n=1\""),
            ("\n+1", "\"'\n+1\""),
            ("\n-1", "\"'\n-1\""),
            ("\n@text", "\"'\n@text\""),
            (" \u{FEFF}\n\t=1", "\"' \u{FEFF}\n\t=1\""),
            ("\u{200B}=1", "'\u{200B}=1"),
            ("\u{2060} +1", "'\u{2060} +1"),
            ("\u{200E}-1", "'\u{200E}-1"),
            ("\u{202E}\u{FEFF}@text", "'\u{202E}\u{FEFF}@text"),
            ("\u{00A0}=1", "'\u{00A0}=1"),
            ("\u{000B}+1", "'\u{000B}+1"),
            ("\u{000C}-1", "'\u{000C}-1"),
            ("\u{0085}@text", "'\u{0085}@text"),
            ("\u{2028}=1", "'\u{2028}=1"),
            ("\u{2029}+1", "'\u{2029}+1")
        ]
        for fixture in fixtures {
            let host = HostConfig(displayName: fixture.text, address: "example.com")
            let sample = PingResult.success(
                hostID: host.id,
                latency: .milliseconds(12),
                metadata: ProbeMetadata(note: fixture.text)
            ).withHostMetadata(from: host)

            let csv = HistoryExporter.csv(samples: [sample], host: host)

            // Check complete adjacent cells without splitting a quoted newline.
            XCTAssertTrue(csv.contains(
                ",\(fixture.cell),example.com,TCP,443,OK,12,,\(fixture.cell),"
            ), fixture.text.debugDescription)
        }
    }

    func testHistoryExporterPreservesNonFormulaWhitespaceAndEmbeddedNewlines() {
        let host = HostConfig(displayName: "-00123", address: "example.com")
        let fixtures: [(note: String, cell: String)] = [
            ("\nordinary text", "\"\nordinary text\""),
            ("ordinary\n=1", "\"ordinary\n=1\""),
            ("\u{00A0}ordinary text", "\u{00A0}ordinary text"),
            (" \n\u{FEFF}", "\" \n\u{FEFF}\""),
            ("line,\n\"quoted\"", "\"line,\n\"\"quoted\"\"\""),
            ("\u{FEFF}ordinary text", "\u{FEFF}ordinary text"),
            ("\u{2060}ordinary text", "\u{2060}ordinary text")
        ]
        for fixture in fixtures {
            let sample = PingResult.success(
                hostID: host.id,
                latency: .milliseconds(-12),
                metadata: ProbeMetadata(note: fixture.note)
            ).withHostMetadata(from: host)

            let csv = HistoryExporter.csv(samples: [sample], host: host)

            XCTAssertTrue(csv.contains(
                ",'\(host.displayName),example.com,TCP,443,OK,-12,,\(fixture.cell),"
            ), fixture.note.debugDescription)
        }
    }

    func testSQLiteCSVExportEscapesStoredLeadingNewlineNotesAcrossWriters() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = SQLiteHistoryStore(url: directory.appendingPathComponent("History.sqlite"))
        let host = HostConfig(displayName: "Host", address: "example.com")
        let sample = PingResult.success(
            hostID: host.id,
            latency: .milliseconds(12),
            metadata: ProbeMetadata(note: " \u{FEFF}\n=1")
        ).withHostMetadata(from: host)
        try await store.appendAndWait([sample])
        let readback = await store.samples(hostID: host.id, since: sample.timestamp, limit: 10)
        XCTAssertEqual(readback.map(\.metadata.note), [sample.metadata.note])
        let arrayURL = directory.appendingPathComponent("array.csv")
        let streamingURL = directory.appendingPathComponent("streaming.csv")

        try HistoryExporter.write(samples: [sample], host: host, format: .csv, to: arrayURL)
        let count = try await store.exportSamples(host: host, since: sample.timestamp, format: .csv, to: streamingURL)

        XCTAssertEqual(count, 1)
        let memory = HistoryExporter.csv(samples: [sample], host: host)
        let arrayFile = try String(contentsOf: arrayURL, encoding: .utf8)
        let streamingFile = try String(contentsOf: streamingURL, encoding: .utf8)
        XCTAssertEqual(arrayFile, memory)
        XCTAssertEqual(streamingFile, memory)
        for (writer, csv) in [("memory", memory), ("array", arrayFile), ("SQLite", streamingFile)] {
            XCTAssertTrue(csv.contains(",OK,12,,\"' \u{FEFF}\n=1\","), writer)
        }
    }

    func testHistoryExporterJSONEncodesNonFiniteStarlinkMetadata() throws {
        let host = HostConfig(displayName: "Starlink", address: "192.168.100.1", method: .starlink, port: 9200)
        // The sanitizing init clears non-finite rates, but the properties are
        // mutable (and persisted/cloud payloads can hold them), so a stored
        // sample can carry one.
        var telemetry = StarlinkTelemetry(state: "CONNECTED")
        telemetry.popPingDropRate = .nan
        let sample = PingResult.success(
            hostID: host.id,
            latency: .milliseconds(22),
            timestamp: Date(timeIntervalSince1970: 1_500),
            metadata: ProbeMetadata(starlink: telemetry)
        ).withHostMetadata(from: host)

        let data = try HistoryExporter.data(samples: [sample], host: host, format: .json)
        XCTAssertTrue(try XCTUnwrap(String(data: data, encoding: .utf8)).contains("\"NaN\""))

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("history.json")
        _ = try HistoryExporter.write(samples: [sample], host: host, format: .json, to: url)
        let written = try XCTUnwrap(String(data: Data(contentsOf: url), encoding: .utf8))
        XCTAssertTrue(written.contains("\"NaN\""))
    }

    func testHistoryExporterWriteMatchesInMemoryFormats() throws {
        let host = HostConfig(displayName: "Export Host", address: "example.com")
        let samples = [
            PingResult.success(
                hostID: host.id,
                latency: .milliseconds(18.4),
                timestamp: Date(timeIntervalSince1970: 1_000),
                metadata: ProbeMetadata(note: "fresh")
            ).withHostMetadata(from: host),
            PingResult.failure(
                hostID: host.id,
                reason: .timeout,
                timestamp: Date(timeIntervalSince1970: 1_001),
                metadata: ProbeMetadata(note: "late")
            ).withHostMetadata(from: host)
        ]
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        for format in [HistoryExportFormat.csv, .text] {
            let url = directory.appendingPathComponent("history.\(format.fileExtension)")
            try HistoryExporter.write(samples: samples, host: host, format: format, to: url)
            let written = try Data(contentsOf: url)

            XCTAssertEqual(written, try HistoryExporter.data(samples: samples, host: host, format: format))
        }

        let jsonURL = directory.appendingPathComponent("history.json")
        try HistoryExporter.write(samples: samples, host: host, format: .json, to: jsonURL)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let text = try container.decode(String.self)
            let fractional = ISO8601DateFormatter()
            fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = fractional.date(from: text) { return date }
            let wholeSeconds = ISO8601DateFormatter()
            wholeSeconds.formatOptions = [.withInternetDateTime]
            if let date = wholeSeconds.date(from: text) { return date }
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Unexpected export timestamp: \(text)"
            )
        }
        let writtenJSON = try decoder.decode(HistoryExportDocumentProbe.self, from: Data(contentsOf: jsonURL))
        let memoryJSON = try decoder.decode(
            HistoryExportDocumentProbe.self,
            from: HistoryExporter.data(samples: samples, host: host, format: .json)
        )

        XCTAssertEqual(writtenJSON.host, memoryJSON.host)
        XCTAssertEqual(writtenJSON.samples, memoryJSON.samples)
        // JSON exports must remain decodable with Foundation's standard
        // whole-second .iso8601 strategy (not only the custom fractional test
        // decoder above).
        let standardDecoder = JSONDecoder()
        standardDecoder.dateDecodingStrategy = .iso8601
        let standardWritten = try standardDecoder.decode(
            HistoryExportDocumentProbe.self,
            from: Data(contentsOf: jsonURL)
        )
        let standardMemory = try standardDecoder.decode(
            HistoryExportDocumentProbe.self,
            from: HistoryExporter.data(samples: samples, host: host, format: .json)
        )
        XCTAssertEqual(standardWritten.host, standardMemory.host)
        XCTAssertEqual(standardWritten.samples, standardMemory.samples)
    }

    func testWidgetSnapshotSummarizesRuntimeState() {
        let primary = HostConfig(displayName: "Cloudflare", address: "1.1.1.1")
        let secondary = HostConfig(displayName: "Gateway", address: "192.168.1.1")
        let primaryResult = PingResult.success(
            hostID: primary.id,
            latency: .milliseconds(16),
            timestamp: Date(timeIntervalSince1970: 5_000)
        ).withHostMetadata(from: primary)
        let secondaryResult = PingResult.failure(
            hostID: secondary.id,
            reason: .timeout,
            timestamp: Date(timeIntervalSince1970: 5_001)
        ).withHostMetadata(from: secondary)
        var primaryHealth = HostHealth(hostID: primary.id)
        primaryHealth.ingest(primaryResult)
        var secondaryHealth = HostHealth(hostID: secondary.id, thresholds: LatencyThresholds(downAfterFailures: 1))
        secondaryHealth.ingest(secondaryResult)
        var primarySeries = SampleSeries(hostID: primary.id)
        primarySeries.append(primaryResult)
        var secondarySeries = SampleSeries(hostID: secondary.id)
        secondarySeries.append(secondaryResult)
        let runtimeSnapshot = RuntimeSnapshot(
            hosts: [primary, secondary],
            primaryHostID: primary.id,
            healthByHost: [
                primary.id: primaryHealth,
                secondary.id: secondaryHealth
            ],
            samplesByHost: [
                primary.id: primarySeries,
                secondary.id: secondarySeries
            ]
        )

        let widgetSnapshot = WidgetSnapshot.make(
            from: runtimeSnapshot,
            networkStatus: .noInternet,
            generatedAt: Date(timeIntervalSince1970: 5_002)
        )

        XCTAssertEqual(widgetSnapshot.primaryHostID, primary.id)
        XCTAssertEqual(widgetSnapshot.hosts.count, 2)
        XCTAssertEqual(widgetSnapshot.hosts.first?.isPrimary, true)
        XCTAssertEqual(
            try XCTUnwrap(widgetSnapshot.health.first { $0.hostID == primary.id }?.latencyMilliseconds),
            16,
            accuracy: 0.01
        )
        XCTAssertEqual(widgetSnapshot.health.first { $0.hostID == secondary.id }?.status, .down)
        XCTAssertEqual(widgetSnapshot.recentSamples.map(\.hostID), [primary.id, secondary.id])
        XCTAssertEqual(widgetSnapshot.networkStatus, .noInternet)
    }

    func testWidgetSnapshotEncodesResolvedAdaptiveColorsForCustomAndAutomaticHosts() throws {
        let custom = HostConfig(
            id: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!,
            displayName: "Custom",
            address: "custom.example",
            displayColor: HostDisplayColor(red: 0.2, green: 0.4, blue: 0.8)
        )
        let automatic = HostConfig(
            id: UUID(uuidString: "00000000-0000-0000-0000-000000000002")!,
            displayName: "Automatic",
            address: "automatic.example"
        )
        let snapshot = WidgetSnapshot.make(from: RuntimeSnapshot(
            hosts: [custom, automatic],
            primaryHostID: custom.id,
            healthByHost: [:],
            samplesByHost: [:]
        ))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(snapshot)) as? [String: Any])
        let encodedHosts = try XCTUnwrap(object["hosts"] as? [[String: Any]])

        XCTAssertEqual(encodedHosts.count, 2)
        for (host, encodedHost) in zip([custom, automatic], encodedHosts) {
            let encodedColor = try XCTUnwrap(encodedHost["displayColor"] as? [String: Any])
            let expected = ResolvedHostDisplayColor(hostID: host.id, displayColor: host.displayColor)
            assertEncodedRGB(encodedColor["light"], equals: expected.components(for: .light))
            assertEncodedRGB(encodedColor["dark"], equals: expected.components(for: .dark))
        }
    }

    func testWidgetSnapshotKeepsEveryEnabledHostInSavedOrderWithoutPresentationCap() {
        var hosts = (0..<7).map { index in
            HostConfig(
                id: UUID(),
                displayName: "Host \(index + 1)",
                address: "host-\(index + 1).example"
            )
        }
        hosts[2].isEnabled = false
        let enabledHosts = hosts.filter(\.isEnabled)
        let snapshot = WidgetSnapshot.make(from: RuntimeSnapshot(
            hosts: hosts,
            primaryHostID: hosts[2].id,
            healthByHost: [:],
            samplesByHost: [:]
        ))

        XCTAssertEqual(snapshot.hosts.map(\.id), enabledHosts.map(\.id))
        XCTAssertEqual(snapshot.hosts.count, 6, "transport must not apply the five-host presentation cap")
        XCTAssertEqual(snapshot.primaryHostID, enabledHosts.first?.id)
        XCTAssertEqual(snapshot.hosts.filter(\.isPrimary).map(\.id), [enabledHosts[0].id])
    }

    func testWidgetSnapshotExcludesForeignMethodsFromPrimaryHealthAndSamples() throws {
        let foreign = try widgetHostWithForeignMethod()
        let measured = HostConfig(displayName: "Measured", address: "measured.example")
        let unmeasured = HostConfig(displayName: "Unmeasured", address: "unmeasured.example")
        let foreignResult = PingResult.success(
            hostID: foreign.id, latency: .milliseconds(10), timestamp: Date(timeIntervalSince1970: 10)
        ).withHostMetadata(from: foreign)
        let measuredResult = PingResult.success(
            hostID: measured.id, latency: .milliseconds(20), timestamp: Date(timeIntervalSince1970: 20)
        ).withHostMetadata(from: measured)
        var healthByHost: [UUID: HostHealth] = [:]
        var samplesByHost: [UUID: SampleSeries] = [:]
        for result in [foreignResult, measuredResult] {
            var health = HostHealth(hostID: result.hostID)
            health.ingest(result)
            healthByHost[result.hostID] = health
            var series = SampleSeries(hostID: result.hostID)
            series.append(result)
            samplesByHost[result.hostID] = series
        }
        let primaryPreferences: [UUID?] = [foreign.id, nil]

        for primaryHostID in primaryPreferences {
            let snapshot = WidgetSnapshot.make(from: RuntimeSnapshot(
                hosts: [foreign, measured, unmeasured],
                primaryHostID: primaryHostID,
                healthByHost: healthByHost,
                samplesByHost: samplesByHost
            ))

            XCTAssertEqual(snapshot.hosts.map(\.id), [measured.id, unmeasured.id])
            XCTAssertEqual(snapshot.primaryHostID, measured.id)
            XCTAssertEqual(snapshot.hosts.filter(\.isPrimary).map(\.id), [measured.id])
            XCTAssertEqual(snapshot.health.map(\.hostID), [measured.id, unmeasured.id])
            XCTAssertEqual(snapshot.health.first { $0.hostID == measured.id }?.status, .healthy)
            XCTAssertEqual(snapshot.health.first { $0.hostID == unmeasured.id }?.status, .noData)
            XCTAssertEqual(snapshot.recentSamples.map(\.id), [measuredResult.id])
        }
    }

    func testWidgetSnapshotWithOnlyForeignMethodsEncodesEmptyHostsAndPreservesNetworkStatus() throws {
        let foreign = try widgetHostWithForeignMethod()
        let result = PingResult.success(
            hostID: foreign.id, latency: .milliseconds(10), timestamp: Date(timeIntervalSince1970: 10)
        ).withHostMetadata(from: foreign)
        var health = HostHealth(hostID: foreign.id)
        health.ingest(result)
        var series = SampleSeries(hostID: foreign.id)
        series.append(result)
        let generatedAt = Date(timeIntervalSince1970: 100)

        let snapshot = WidgetSnapshot.make(
            from: RuntimeSnapshot(
                hosts: [foreign], primaryHostID: foreign.id,
                healthByHost: [foreign.id: health], samplesByHost: [foreign.id: series]
            ),
            networkStatus: .noInternet,
            generatedAt: generatedAt
        )

        XCTAssertNil(snapshot.primaryHostID)
        XCTAssertTrue(snapshot.hosts.isEmpty)
        XCTAssertTrue(snapshot.health.isEmpty)
        XCTAssertTrue(snapshot.recentSamples.isEmpty)
        XCTAssertEqual(snapshot.networkStatus, .noInternet)
        XCTAssertEqual(snapshot.generatedAt, generatedAt)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        XCTAssertEqual(try decoder.decode(WidgetSnapshot.self, from: encoder.encode(snapshot)), snapshot)
    }

    private func widgetHostWithForeignMethod() throws -> HostConfig {
        let host = HostConfig(displayName: "Future", address: "future.example")
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(host)) as? [String: Any])
        object["method"] = "future-transport"
        return try JSONDecoder().decode(HostConfig.self, from: JSONSerialization.data(withJSONObject: object))
    }

    func testWidgetSnapshotDecodesHostsWithoutDisplayColor() throws {
        let host = HostConfig(displayName: "Legacy", address: "legacy.example")
        let snapshot = WidgetSnapshot.make(from: RuntimeSnapshot(
            hosts: [host],
            primaryHostID: host.id,
            healthByHost: [:],
            samplesByHost: [:]
        ))
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let encoded = try encoder.encode(snapshot)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        var hosts = try XCTUnwrap(object["hosts"] as? [[String: Any]])
        hosts[0].removeValue(forKey: "displayColor")
        object["hosts"] = hosts
        let legacyData = try JSONSerialization.data(withJSONObject: object)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        let decoded = try decoder.decode(WidgetSnapshot.self, from: legacyData)

        XCTAssertEqual(decoded.hosts.map(\.id), [host.id])
    }

    func testWidgetSnapshotUsesDefaultHealthForHostWithoutRecordedHealth() {
        let host = HostConfig(displayName: "Edge", address: "9.9.9.9")
        let runtimeSnapshot = RuntimeSnapshot(
            hosts: [host],
            primaryHostID: host.id,
            healthByHost: [:],
            samplesByHost: [:]
        )

        let widgetSnapshot = WidgetSnapshot.make(
            from: runtimeSnapshot,
            generatedAt: Date(timeIntervalSince1970: 10)
        )

        let health = widgetSnapshot.health.first { $0.hostID == host.id }
        XCTAssertEqual(health?.status, .noData)
        XCTAssertNil(health?.latencyMilliseconds)
        XCTAssertEqual(health?.consecutiveFailureCount, 0)
        XCTAssertNil(health?.latestResultAt)
    }

    private func assertEncodedRGB(
        _ encodedValue: Any?,
        equals expected: HostDisplayColor,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        guard let encoded = encodedValue as? [String: Any],
              let red = encoded["red"] as? Double,
              let green = encoded["green"] as? Double,
              let blue = encoded["blue"] as? Double else {
            XCTFail("Expected encoded RGB object", file: file, line: line)
            return
        }
        XCTAssertEqual(red, expected.red, accuracy: 0.000_001, file: file, line: line)
        XCTAssertEqual(green, expected.green, accuracy: 0.000_001, file: file, line: line)
        XCTAssertEqual(blue, expected.blue, accuracy: 0.000_001, file: file, line: line)
    }

    func testWidgetSnapshotLimitsSamplesPerHostAndSortsByTimestamp() {
        let host = HostConfig(displayName: "Edge", address: "9.9.9.9")
        var series = SampleSeries(hostID: host.id, capacity: 500)
        for index in 0..<5 {
            series.append(.success(
                hostID: host.id,
                latency: .milliseconds(Double(index + 1)),
                timestamp: Date(timeIntervalSince1970: Double(index))
            ))
        }

        let runtimeSnapshot = RuntimeSnapshot(
            hosts: [host],
            primaryHostID: host.id,
            healthByHost: [:],
            samplesByHost: [host.id: series]
        )

        let widgetSnapshot = WidgetSnapshot.make(
            from: runtimeSnapshot,
            sampleLimitPerHost: 3,
            generatedAt: Date(timeIntervalSince1970: 100)
        )

        // Keeps the 3 newest samples per host (timestamps 2, 3, 4), sorted ascending.
        XCTAssertEqual(
            widgetSnapshot.recentSamples.map { $0.timestamp.timeIntervalSince1970 },
            [2, 3, 4]
        )
    }

    func testWidgetSnapshotContentComparisonIgnoresGeneratedAt() {
        let host = HostConfig(displayName: "Edge", address: "9.9.9.9")
        let runtimeSnapshot = RuntimeSnapshot(
            hosts: [host],
            primaryHostID: host.id,
            healthByHost: [:],
            samplesByHost: [:]
        )

        let first = WidgetSnapshot.make(
            from: runtimeSnapshot,
            generatedAt: Date(timeIntervalSince1970: 100)
        )
        let second = WidgetSnapshot.make(
            from: runtimeSnapshot,
            generatedAt: Date(timeIntervalSince1970: 200)
        )

        XCTAssertNotEqual(first, second)
        XCTAssertTrue(first.hasSameContent(as: second))
    }

    func testWidgetSnapshotPublishPolicyReloadsInitialSnapshot() {
        let policy = WidgetSnapshotPublishPolicy(heartbeatInterval: 300, timelineReloadInterval: 300)
        let snapshot = WidgetSnapshot.empty

        let decision = policy.decision(for: snapshot, previousSnapshot: nil, lastTimelineReloadAt: nil)

        XCTAssertTrue(decision.shouldSave)
        XCTAssertTrue(decision.shouldReloadTimeline)
        XCTAssertTrue(decision.shouldReloadControls)
    }

    func testWidgetSnapshotPublishPolicyReloadsControlsOnlyForControlRelevantState() {
        let policy = WidgetSnapshotPublishPolicy(heartbeatInterval: 300, timelineReloadInterval: 300)
        let hostID = UUID()
        let generatedAt = Date(timeIntervalSince1970: 1_000)
        let previous = WidgetSnapshot(
            primaryHostID: hostID,
            hosts: [WidgetHost(id: hostID, displayName: "Edge", address: "1.1.1.1", method: .tcp, port: 443, isPrimary: true)],
            health: [WidgetHostHealth(hostID: hostID, status: .healthy, latencyMilliseconds: 12, consecutiveFailureCount: 0, failureReason: nil, latestResultAt: generatedAt)],
            recentSamples: [],
            networkStatus: .connected,
            generatedAt: generatedAt,
            monitoring: WidgetMonitoringContext(isActive: true, scope: .focused)
        )
        var latencyOnly = previous
        latencyOnly.generatedAt = generatedAt.addingTimeInterval(301)
        latencyOnly.health[0].latencyMilliseconds = 34
        latencyOnly.health[0].latestResultAt = latencyOnly.generatedAt
        var statusChanged = latencyOnly
        statusChanged.health[0].status = .down
        var scopeChanged = latencyOnly
        scopeChanged.monitoring = WidgetMonitoringContext(isActive: true, scope: .allHosts)

        XCTAssertFalse(policy.decision(for: latencyOnly, previousSnapshot: previous, lastTimelineReloadAt: generatedAt).shouldReloadControls)
        XCTAssertTrue(policy.decision(for: statusChanged, previousSnapshot: previous, lastTimelineReloadAt: generatedAt).shouldReloadControls)
        XCTAssertTrue(policy.decision(for: scopeChanged, previousSnapshot: previous, lastTimelineReloadAt: generatedAt).shouldReloadControls)
    }

    func testWidgetSnapshotPublishPolicySkipsUnchangedFreshSnapshot() {
        let policy = WidgetSnapshotPublishPolicy(heartbeatInterval: 300, timelineReloadInterval: 300)
        let previous = WidgetSnapshot.empty
        var current = previous
        current.generatedAt = previous.generatedAt.addingTimeInterval(60)

        let decision = policy.decision(for: current, previousSnapshot: previous, lastTimelineReloadAt: previous.generatedAt)

        XCTAssertFalse(decision.shouldSave)
        XCTAssertFalse(decision.shouldReloadTimeline)
    }

    func testWidgetSnapshotPublishPolicyIgnoresLatencyButPublishesStatusChanges() {
        let policy = WidgetSnapshotPublishPolicy(heartbeatInterval: 300, timelineReloadInterval: 300)
        let hostID = UUID()
        let generatedAt = Date(timeIntervalSince1970: 1_000)
        let previous = WidgetSnapshot(
            primaryHostID: hostID,
            hosts: [WidgetHost(id: hostID, displayName: "Edge", address: "1.1.1.1", method: .tcp, port: 443, isPrimary: true)],
            health: [WidgetHostHealth(hostID: hostID, status: .healthy, latencyMilliseconds: 12, consecutiveFailureCount: 0, failureReason: nil, latestResultAt: generatedAt)],
            recentSamples: [],
            networkStatus: .connected,
            generatedAt: generatedAt
        )
        var latencyOnly = previous
        latencyOnly.generatedAt = generatedAt.addingTimeInterval(60)
        latencyOnly.health[0].latencyMilliseconds = 34
        latencyOnly.health[0].latestResultAt = latencyOnly.generatedAt
        latencyOnly.health[0].consecutiveFailureCount = 1
        var failed = latencyOnly
        failed.health[0].status = .down
        failed.health[0].failureReason = .timeout

        let latencyDecision = policy.decision(
            for: latencyOnly,
            previousSnapshot: previous,
            lastTimelineReloadAt: generatedAt
        )
        let failureDecision = policy.decision(
            for: failed,
            previousSnapshot: previous,
            lastTimelineReloadAt: generatedAt
        )

        XCTAssertFalse(latencyDecision.shouldSave)
        XCTAssertFalse(latencyDecision.shouldReloadTimeline)
        XCTAssertTrue(failureDecision.shouldSave)
        XCTAssertTrue(failureDecision.shouldReloadTimeline)
    }

    func testWidgetSnapshotPublishPolicySavesHeartbeatWithoutReloadingTimeline() {
        let policy = WidgetSnapshotPublishPolicy(heartbeatInterval: 300, timelineReloadInterval: 300)
        let previous = WidgetSnapshot.empty
        var current = previous
        current.generatedAt = previous.generatedAt.addingTimeInterval(301)

        let decision = policy.decision(for: current, previousSnapshot: previous, lastTimelineReloadAt: previous.generatedAt)

        XCTAssertTrue(decision.shouldSave)
        XCTAssertFalse(decision.shouldReloadTimeline)
    }

    func testWidgetSnapshotPublishPolicyThrottlesSampleOnlyChanges() {
        let policy = WidgetSnapshotPublishPolicy(heartbeatInterval: 300, timelineReloadInterval: 300)
        var previous = WidgetSnapshot.empty
        previous.generatedAt = Date(timeIntervalSince1970: 1_000)
        var current = previous
        current.generatedAt = previous.generatedAt.addingTimeInterval(60)
        current.recentSamples = [
            WidgetSample(result: PingResult(
                id: UUID(),
                hostID: UUID(),
                timestamp: current.generatedAt,
                latency: .milliseconds(20),
                failureReason: nil
            ))
        ]

        let decision = policy.decision(for: current, previousSnapshot: previous, lastTimelineReloadAt: previous.generatedAt)

        XCTAssertFalse(decision.shouldSave)
        XCTAssertFalse(decision.shouldReloadTimeline)
    }

    func testWidgetSnapshotPublishPolicySavesAndReloadsCoalescedSampleChanges() {
        let policy = WidgetSnapshotPublishPolicy(heartbeatInterval: 300, timelineReloadInterval: 300)
        var previous = WidgetSnapshot.empty
        previous.generatedAt = Date(timeIntervalSince1970: 1_000)
        var current = previous
        current.generatedAt = previous.generatedAt.addingTimeInterval(301)
        current.recentSamples = [
            WidgetSample(result: PingResult(
                id: UUID(),
                hostID: UUID(),
                timestamp: current.generatedAt,
                latency: .milliseconds(20),
                failureReason: nil
            ))
        ]

        let decision = policy.decision(for: current, previousSnapshot: previous, lastTimelineReloadAt: previous.generatedAt)

        XCTAssertTrue(decision.shouldSave)
        XCTAssertTrue(decision.shouldReloadTimeline)
    }

    func testWidgetSnapshotStorePersistsEncodedSnapshot() async throws {
        let suiteName = "pingscope-widget-tests-\(UUID().uuidString)"
        let store = WidgetSnapshotStore(suiteName: suiteName, key: "snapshot")
        let inspectionDefaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let hostID = UUID()
        let snapshot = WidgetSnapshot(
            primaryHostID: hostID,
            hosts: [
                WidgetHost(id: hostID, displayName: "Cloudflare", address: "1.1.1.1", method: .tcp, port: 443, isPrimary: true)
            ],
            health: [
                WidgetHostHealth(
                    hostID: hostID,
                    status: .healthy,
                    latencyMilliseconds: 14,
                    consecutiveFailureCount: 0,
                    failureReason: nil,
                    latestResultAt: Date(timeIntervalSince1970: 6_000)
                )
            ],
            recentSamples: [],
            networkStatus: .connected,
            generatedAt: Date(timeIntervalSince1970: 6_001)
        )

        await store.save(snapshot)
        let loaded = await store.load()

        XCTAssertEqual(loaded, snapshot)
        XCTAssertNotNil(inspectionDefaults.data(forKey: WidgetSnapshotStore.legacyKey))
        await store.delete()
        let deleted = await store.load()
        XCTAssertNil(deleted)
        XCTAssertNil(inspectionDefaults.data(forKey: WidgetSnapshotStore.legacyKey))
    }

    /// The legacy `widgetData` blob is written with an ISO-8601 date encoder, so
    /// its only reader (the widget's fallback path) must decode with `.iso8601`.
    /// The default strategy always throws on the Date fields, which silently
    /// killed the widget's legacy fallback branch.
    func testLegacyWidgetKeepsUnmeasuredHostWithoutInventingAFailure() async throws {
        let suiteName = "pingscope-widget-no-sample-\(UUID())"
        let store = WidgetSnapshotStore(suiteName: suiteName, key: "snapshot")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let host = WidgetHost(id: UUID(), displayName: "H", address: "1.1.1.1", method: .tcp, port: 443, isPrimary: true)
        await store.save(WidgetSnapshot(
            primaryHostID: host.id, hosts: [host], health: [], recentSamples: [],
            networkStatus: .connected, generatedAt: Date()
        ))
        let raw = try XCTUnwrap(defaults.data(forKey: WidgetSnapshotStore.legacyKey))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: raw) as? [String: Any])
        XCTAssertEqual((object["hosts"] as? [[String: Any]])?.count, 1)
        XCTAssertEqual((object["results"] as? [[String: Any]])?.count, 0)
    }

    func testLegacyWidgetBlobRoundTripsWithISO8601Decoder() async throws {
        let suiteName = "pingscope-widget-legacy-tests-\(UUID().uuidString)"
        let store = WidgetSnapshotStore(suiteName: suiteName, key: "snapshot")
        let inspectionDefaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { inspectionDefaults.removePersistentDomain(forName: suiteName) }
        let hostID = UUID()
        await store.save(WidgetSnapshot(
            primaryHostID: hostID,
            hosts: [WidgetHost(id: hostID, displayName: "H", address: "1.1.1.1", method: .https, port: 443, isPrimary: true)],
            health: [WidgetHostHealth(hostID: hostID, status: .healthy, latencyMilliseconds: 7, consecutiveFailureCount: 0, failureReason: nil, latestResultAt: Date(timeIntervalSince1970: 6_000))],
            recentSamples: [],
            networkStatus: .connected,
            generatedAt: Date(timeIntervalSince1970: 6_001)
        ))

        let raw = try XCTUnwrap(inspectionDefaults.data(forKey: WidgetSnapshotStore.legacyKey))
        // Mirrors the widget target's WidgetData / Provider.loadLegacyData decoder.
        struct LegacyMirror: Decodable {
            struct Result: Decodable {
                var hostID: UUID
                var latencyMS: Double?
                var isSuccess: Bool
                var timestamp: Date
            }
            var results: [Result]
            var lastUpdate: Date
        }
        let widgetDecoder = JSONDecoder()
        widgetDecoder.dateDecodingStrategy = .iso8601

        let decoded = try widgetDecoder.decode(LegacyMirror.self, from: raw)
        XCTAssertEqual(decoded.lastUpdate, Date(timeIntervalSince1970: 6_001))
        XCTAssertEqual(decoded.results.map(\.hostID), [hostID])
        XCTAssertThrowsError(
            try JSONDecoder().decode(LegacyMirror.self, from: raw),
            "a default-strategy decoder must not silently pass; the widget must use .iso8601"
        )
    }

    func testLegacyWidgetBlobSelectsNewestHealthOrSampleWithoutStaleLatency() async throws {
        let suiteName = "pingscope-widget-legacy-order-\(UUID().uuidString)"
        let store = WidgetSnapshotStore(suiteName: suiteName, key: "snapshot")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let hostID = UUID()
        let healthDate = Date(timeIntervalSince1970: 6_000)
        struct LegacyMirror: Decodable {
            struct Result: Decodable {
                let latencyMS: Double?
                let isSuccess: Bool
                let timestamp: Date
            }
            let results: [Result]
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        for offset in [-1.0, 0.0, 2.0] {
            let sampleDate = healthDate.addingTimeInterval(offset)
            await store.save(WidgetSnapshot(
                primaryHostID: hostID,
                hosts: [WidgetHost(id: hostID, displayName: "H", address: "1.1.1.1", method: .tcp, port: 443, isPrimary: true)],
                health: [WidgetHostHealth(hostID: hostID, status: .healthy, latencyMilliseconds: 7, consecutiveFailureCount: 0, failureReason: nil, latestResultAt: healthDate)],
                recentSamples: [WidgetSample(result: PingResult.failure(hostID: hostID, reason: .timeout, timestamp: sampleDate))],
                networkStatus: .connected,
                generatedAt: healthDate.addingTimeInterval(3)
            ))
            let raw = try XCTUnwrap(defaults.data(forKey: WidgetSnapshotStore.legacyKey))
            let result = try XCTUnwrap(decoder.decode(LegacyMirror.self, from: raw).results.first)
            XCTAssertEqual(result.timestamp, max(healthDate, sampleDate))
            XCTAssertEqual(result.isSuccess, offset <= 0)
            XCTAssertEqual(result.latencyMS, offset <= 0 ? 7 : nil)
        }
    }

    func testWidgetSnapshotStoreRefreshesLegacyBlobOnEverySave() async throws {
        let suiteName = "pingscope-widget-legacy-once-tests-\(UUID().uuidString)"
        let store = WidgetSnapshotStore(suiteName: suiteName, key: "snapshot")
        let inspectionDefaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { inspectionDefaults.removePersistentDomain(forName: suiteName) }
        let hostID = UUID()

        await store.save(WidgetSnapshot(
            primaryHostID: hostID,
            hosts: [WidgetHost(id: hostID, displayName: "H", address: "1.1.1.1", method: .https, port: 443, isPrimary: true)],
            health: [WidgetHostHealth(hostID: hostID, status: .healthy, latencyMilliseconds: 7, consecutiveFailureCount: 0, failureReason: nil, latestResultAt: Date(timeIntervalSince1970: 6_000))],
            recentSamples: [],
            networkStatus: .connected,
            generatedAt: Date(timeIntervalSince1970: 6_001)
        ))
        let firstLegacyBlob = try XCTUnwrap(inspectionDefaults.data(forKey: WidgetSnapshotStore.legacyKey))

        await store.save(WidgetSnapshot(
            primaryHostID: hostID,
            hosts: [WidgetHost(id: hostID, displayName: "H", address: "1.1.1.1", method: .https, port: 443, isPrimary: true)],
            health: [WidgetHostHealth(hostID: hostID, status: .healthy, latencyMilliseconds: 11, consecutiveFailureCount: 0, failureReason: nil, latestResultAt: Date(timeIntervalSince1970: 7_000))],
            recentSamples: [],
            networkStatus: .connected,
            generatedAt: Date(timeIntervalSince1970: 7_001)
        ))

        // The legacy blob is the widget's fallback when the primary snapshot
        // fails to decode: it must track the latest save, not freeze at the
        // first-ever write.
        let refreshedLegacyBlob = try XCTUnwrap(inspectionDefaults.data(forKey: WidgetSnapshotStore.legacyKey))
        XCTAssertNotEqual(refreshedLegacyBlob, firstLegacyBlob)
        struct LegacyMirror: Decodable {
            var lastUpdate: Date
        }
        let widgetDecoder = JSONDecoder()
        widgetDecoder.dateDecodingStrategy = .iso8601
        XCTAssertEqual(
            try widgetDecoder.decode(LegacyMirror.self, from: refreshedLegacyBlob).lastUpdate,
            Date(timeIntervalSince1970: 7_001)
        )
    }

    private func temporaryHistoryURL() -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("pingscope-history-tests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent("History.sqlite")
    }

    private func metadataJSON(hostID: UUID, db: OpaquePointer?) throws -> String? {
        var statement: OpaquePointer?
        XCTAssertEqual(
            sqlite3_prepare_v2(db, "SELECT metadata_json FROM ping_samples WHERE host_id = ?;", -1, &statement, nil),
            SQLITE_OK
        )
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, hostID.uuidString, -1, sqliteTransientForTests)
        XCTAssertEqual(sqlite3_step(statement), SQLITE_ROW)
        guard let text = sqlite3_column_text(statement, 0) else { return nil }
        return String(cString: text)
    }

    private func createLegacyHistoryDatabase(url: URL, host: HostConfig, timestamp: Date) throws {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(url.path, &db, SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE, nil), SQLITE_OK)
        defer { sqlite3_close(db) }
        let createSQL = """
        CREATE TABLE ping_samples (
            id TEXT PRIMARY KEY, host_id TEXT NOT NULL, address TEXT NOT NULL, method TEXT NOT NULL,
            port INTEGER, timestamp REAL NOT NULL, latency_ms REAL, failure_reason TEXT,
            metadata_note TEXT, metadata_json TEXT
        );
        """
        XCTAssertEqual(sqlite3_exec(db, createSQL, nil, nil, nil), SQLITE_OK)
        let insertSQL = """
        INSERT INTO ping_samples
        (id, host_id, address, method, port, timestamp, latency_ms)
        VALUES (?, ?, ?, ?, ?, ?, ?);
        """
        var statement: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(db, insertSQL, -1, &statement, nil), SQLITE_OK)
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, UUID().uuidString, -1, sqliteTransientForTests)
        sqlite3_bind_text(statement, 2, host.id.uuidString, -1, sqliteTransientForTests)
        sqlite3_bind_text(statement, 3, host.address, -1, sqliteTransientForTests)
        sqlite3_bind_text(statement, 4, host.method.rawValue, -1, sqliteTransientForTests)
        sqlite3_bind_int64(statement, 5, Int64(host.port ?? 443))
        sqlite3_bind_double(statement, 6, timestamp.timeIntervalSince1970)
        sqlite3_bind_double(statement, 7, 15)
        XCTAssertEqual(sqlite3_step(statement), SQLITE_DONE)
    }

    private func historyColumnNames(url: URL) throws -> Set<String> {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil), SQLITE_OK)
        defer { sqlite3_close(db) }
        var statement: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(db, "PRAGMA table_info('ping_samples');", -1, &statement, nil), SQLITE_OK)
        defer { sqlite3_finalize(statement) }
        var names = Set<String>()
        while sqlite3_step(statement) == SQLITE_ROW {
            if let text = sqlite3_column_text(statement, 1) {
                names.insert(String(cString: text))
            }
        }
        return names
    }

    private func queryPlanDetails(db: OpaquePointer?, sql: String) throws -> [String] {
        var statement: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(db, sql, -1, &statement, nil), SQLITE_OK)
        defer { sqlite3_finalize(statement) }
        var details: [String] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            if let text = sqlite3_column_text(statement, 3) {
                details.append(String(cString: text))
            }
        }
        return details
    }

    private func installFailingSyncMarkTrigger(url: URL, sampleID: UUID) throws {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE, nil), SQLITE_OK)
        defer { sqlite3_close(db) }
        let sql = """
        CREATE TRIGGER fail_sync_mark
        BEFORE UPDATE OF synced ON ping_samples
        WHEN NEW.id = '\(sampleID.uuidString)'
        BEGIN
            SELECT RAISE(ABORT, 'forced sync mark failure');
        END;
        """
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
    }

    private func insertRawHistorySample(_ sample: PingResult, url: URL) throws {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE, nil), SQLITE_OK)
        defer { sqlite3_close(db) }
        let sql = """
        INSERT INTO ping_samples
        (id, host_id, address, method, port, timestamp, latency_ms)
        VALUES (?, ?, ?, ?, ?, ?, ?);
        """
        var statement: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(db, sql, -1, &statement, nil), SQLITE_OK)
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, sample.id.uuidString, -1, sqliteTransientForTests)
        sqlite3_bind_text(statement, 2, sample.hostID.uuidString, -1, sqliteTransientForTests)
        sqlite3_bind_text(statement, 3, sample.address, -1, sqliteTransientForTests)
        sqlite3_bind_text(statement, 4, sample.method.rawValue, -1, sqliteTransientForTests)
        if let port = sample.port {
            sqlite3_bind_int64(statement, 5, Int64(port))
        } else {
            sqlite3_bind_null(statement, 5)
        }
        sqlite3_bind_double(statement, 6, sample.timestamp.timeIntervalSince1970)
        sqlite3_bind_double(statement, 7, try XCTUnwrap(sample.latency).milliseconds)
        XCTAssertEqual(sqlite3_step(statement), SQLITE_DONE)
    }

    private func installFailingHistoryPruneTrigger(url: URL) throws {
        try executeHistorySQL(
            """
            CREATE TRIGGER fail_history_prune
            BEFORE DELETE ON ping_samples
            BEGIN
                SELECT RAISE(ABORT, 'forced history prune failure');
            END;
            """,
            url: url
        )
    }

    private func removeFailingHistoryPruneTrigger(url: URL) throws {
        try executeHistorySQL("DROP TRIGGER fail_history_prune;", url: url)
    }

    private func executeHistorySQL(_ sql: String, url: URL) throws {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE, nil), SQLITE_OK)
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
    }

    private func insertRawLocations(host: HostConfig, startingAt timestamp: Date, url: URL) throws {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE, nil), SQLITE_OK)
        defer { sqlite3_close(db) }
        let sql = """
        INSERT INTO ping_samples
        (id, host_id, address, method, port, timestamp, latency_ms, latitude, longitude)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?);
        """
        var statement: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(db, sql, -1, &statement, nil), SQLITE_OK)
        defer { sqlite3_finalize(statement) }
        let coordinates: [(Double?, Double?)] = [(37, nil), (91, -122), (37, 181)]
        for (index, coordinates) in coordinates.enumerated() {
            sqlite3_bind_text(statement, 1, UUID().uuidString, -1, sqliteTransientForTests)
            sqlite3_bind_text(statement, 2, host.id.uuidString, -1, sqliteTransientForTests)
            sqlite3_bind_text(statement, 3, host.address, -1, sqliteTransientForTests)
            sqlite3_bind_text(statement, 4, host.method.rawValue, -1, sqliteTransientForTests)
            sqlite3_bind_int64(statement, 5, Int64(host.port ?? 443))
            sqlite3_bind_double(statement, 6, timestamp.addingTimeInterval(Double(index)).timeIntervalSince1970)
            sqlite3_bind_double(statement, 7, 10)
            if let latitude = coordinates.0 { sqlite3_bind_double(statement, 8, latitude) }
            else { sqlite3_bind_null(statement, 8) }
            if let longitude = coordinates.1 { sqlite3_bind_double(statement, 9, longitude) }
            else { sqlite3_bind_null(statement, 9) }
            XCTAssertEqual(sqlite3_step(statement), SQLITE_DONE)
            sqlite3_reset(statement)
            sqlite3_clear_bindings(statement)
        }
    }

    private func insertRawLatencies(
        _ latencies: [Double],
        host: HostConfig,
        startingAt timestamp: Date,
        url: URL
    ) throws {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE, nil), SQLITE_OK)
        defer { sqlite3_close(db) }
        let sql = """
        INSERT INTO ping_samples
        (id, host_id, address, method, port, timestamp, latency_ms)
        VALUES (?, ?, ?, ?, ?, ?, ?);
        """
        var statement: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(db, sql, -1, &statement, nil), SQLITE_OK)
        defer { sqlite3_finalize(statement) }

        for (index, latency) in latencies.enumerated() {
            sqlite3_bind_text(statement, 1, UUID().uuidString, -1, sqliteTransientForTests)
            sqlite3_bind_text(statement, 2, host.id.uuidString, -1, sqliteTransientForTests)
            sqlite3_bind_text(statement, 3, host.address, -1, sqliteTransientForTests)
            sqlite3_bind_text(statement, 4, host.method.rawValue, -1, sqliteTransientForTests)
            if let port = host.port {
                sqlite3_bind_int64(statement, 5, Int64(port))
            } else {
                sqlite3_bind_null(statement, 5)
            }
            sqlite3_bind_double(statement, 6, timestamp.addingTimeInterval(Double(index)).timeIntervalSince1970)
            sqlite3_bind_double(statement, 7, latency)
            XCTAssertEqual(sqlite3_step(statement), SQLITE_DONE)
            sqlite3_reset(statement)
            sqlite3_clear_bindings(statement)
        }
    }
}

private let sqliteTransientForTests = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

private actor RecordingHistoryStore: PingHistoryStore {
    private var stored: [PingResult] = []

    func append(_ result: PingResult) async {
        stored.append(result)
    }

    func samples(hostID: UUID, since: Date, limit: Int) async -> [PingResult] {
        Array(stored.filter { $0.hostID == hostID && $0.timestamp >= since }.prefix(limit))
    }

    func latestSamples(hostID: UUID, since: Date, limit: Int) async -> [PingResult] {
        Array(stored
            .filter { $0.hostID == hostID && $0.timestamp >= since }
            .sorted { $0.timestamp > $1.timestamp }
            .prefix(max(1, limit)))
    }

    func prune(olderThan cutoff: Date) async {
        stored.removeAll { $0.timestamp < cutoff }
    }

    func deleteAll() async {
        stored.removeAll()
    }

    func waitForSamples(count: Int) async -> [PingResult] {
        for _ in 0..<80 {
            if stored.count >= count {
                return stored
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return stored
    }
}

private actor FailingHistoryStore: PingHistoryStore {
    private(set) var appendAttemptCount = 0

    enum Failure: Error {
        case unavailable
    }

    func append(_ result: PingResult) async {
        appendAttemptCount += 1
    }

    func appendAndWait(_ results: [PingResult]) async throws {
        appendAttemptCount += 1
        throw Failure.unavailable
    }

    func samples(hostID: UUID, since: Date, limit: Int) async -> [PingResult] {
        []
    }

    func latestSamples(hostID: UUID, since: Date, limit: Int) async -> [PingResult] {
        []
    }

    func prune(olderThan cutoff: Date) async {}

    func deleteAll() async {}
}

private actor BatchRecordingHistoryStore: PingHistoryStore {
    private var batches: [[PingResult]] = []

    func append(_ result: PingResult) async {
        batches.append([result])
    }

    func appendAndWait(_ results: [PingResult]) async throws {
        batches.append(results)
    }

    func samples(hostID: UUID, since: Date, limit: Int) async -> [PingResult] { [] }
    func latestSamples(hostID: UUID, since: Date, limit: Int) async -> [PingResult] { [] }
    func prune(olderThan cutoff: Date) async {}
    func deleteAll() async {}

    func recordedBatches() -> [[PingResult]] { batches }
}

private final class ColumnMigrationBarrier: @unchecked Sendable {
    private let condition = NSCondition()
    private var arrivals = 0
    private(set) var timedOut = false

    /// Holds the first two migrators until both have observed the missing
    /// column, forcing the concurrent ADD COLUMN race deterministically.
    /// Bounded so a missing second migrant fails the assertion instead of
    /// hanging the test run.
    func arrive(timeout: TimeInterval = 2) {
        let deadline = Date().addingTimeInterval(timeout)
        condition.lock()
        defer { condition.unlock() }
        arrivals += 1
        if arrivals == 2 {
            condition.broadcast()
        } else if arrivals < 2 {
            while arrivals < 2 {
                if !condition.wait(until: deadline) {
                    timedOut = true
                    break
                }
            }
        }
    }
}

private final class SQLiteTransactionObservation: @unchecked Sendable {
    private let lock = NSLock()
    private var recordedEvents: [SQLiteHistoryTransactionEvent] = []

    func record(_ event: SQLiteHistoryTransactionEvent) {
        lock.lock()
        recordedEvents.append(event)
        lock.unlock()
    }

    var events: [SQLiteHistoryTransactionEvent] {
        lock.lock()
        defer { lock.unlock() }
        return recordedEvents
    }
}

private struct HistoryExportDocumentProbe: Decodable {
    var host: HostConfig
    var samples: [PingResult]
}
