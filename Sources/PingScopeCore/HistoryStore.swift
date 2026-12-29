import Foundation
import SQLite3

public struct HistoryWeeklyDigestSample: Equatable, Sendable, Identifiable {
    public let id: UUID
    public let hostID: UUID
    public let timestamp: Date
    public let latencyMilliseconds: Double?
    public let failureReason: FailureReason?
    public let lossFractionOverride: Double?
    public let networkInterface: String?
    public let networkName: String?

    public var isSuccess: Bool {
        latencyMilliseconds != nil && failureReason == nil
    }

    public init(
        id: UUID,
        hostID: UUID,
        timestamp: Date,
        latencyMilliseconds: Double?,
        failureReason: FailureReason?,
        lossFractionOverride: Double?,
        networkInterface: String?,
        networkName: String?
    ) {
        self.id = id
        self.hostID = hostID
        self.timestamp = timestamp
        self.latencyMilliseconds = latencyMilliseconds
        self.failureReason = failureReason
        self.lossFractionOverride = lossFractionOverride
        self.networkInterface = NetworkInterfaceNormalizer.normalize(networkInterface)
        self.networkName = networkName
    }

    public init(_ sample: PingResult) {
        self.init(
            id: sample.id,
            hostID: sample.hostID,
            timestamp: sample.timestamp,
            latencyMilliseconds: sample.latency?.milliseconds,
            failureReason: sample.failureReason,
            lossFractionOverride: sample.metadata.starlink?.popPingDropRate,
            networkInterface: sample.networkInterface,
            networkName: sample.networkName
        )
    }

    fileprivate static func isOrderedBefore(
        _ lhs: HistoryWeeklyDigestSample,
        _ rhs: HistoryWeeklyDigestSample
    ) -> Bool {
        if lhs.hostID != rhs.hostID { return lhs.hostID.uuidString < rhs.hostID.uuidString }
        if lhs.timestamp != rhs.timestamp { return lhs.timestamp < rhs.timestamp }
        return lhs.id.uuidString < rhs.id.uuidString
    }
}

/// Durable storage for sample-deletion tombstones that still need to reach
/// CloudKit. SQLite-backed history stores implement this so the queue can grow
/// without rewriting every ID into UserDefaults.
public protocol PendingSampleDeletionStoring: Sendable {
    func pendingSampleDeletions() async throws -> Set<UUID>
    func markPendingSampleDeletions(_ ids: [UUID]) async
    func confirmSampleDeletions(_ ids: [UUID]) async throws
}

/// Cloud sync metadata colocated with history so deletes and their outbox
/// entries commit together, and rejected host versions use indexed lookups.
public protocol CloudSyncHistoryMetadataStoring: PendingSampleDeletionStoring {
    func pendingSampleDeletionBatch(limit: Int) async throws -> [UUID]
    func pendingSampleDeletionBatch(limit: Int, after id: UUID?) async throws -> [UUID]
    func pendingSampleDeletions(matching ids: [UUID]) async throws -> Set<UUID>
    func deleteSamplesAndMarkPendingDeletions(ids: [UUID]) async throws
    func rejectedHostVersionReceipt(
        hostID: UUID, wireModifiedAt: Date, receivedAtIfNew: Date?
    ) async throws -> Date?
    func removeRejectedHostVersions(hostID: UUID) async throws
}

/// Position in the newest-first durable sample outbox. The ID breaks ties
/// without depending on the cursor row still existing on a later read.
public struct PingHistoryOutboxCursor: Equatable, Sendable {
    public let timestamp: Date
    public let id: UUID

    public init(sample: PingResult) {
        timestamp = sample.timestamp
        id = sample.id
    }
}

public protocol PingHistoryStore: Sendable {
    func append(_ result: PingResult) async
    func append(_ results: [PingResult]) async
    func appendAndWait(_ results: [PingResult]) async throws
    func upsertRemoteSamples(_ results: [PingResult]) async throws
    func deleteSamples(ids: [UUID]) async throws
    func unsyncedSamples(limit: Int) async throws -> [PingResult]
    func unsyncedSamples(limit: Int, after cursor: PingHistoryOutboxCursor?) async throws -> [PingResult]
    func unsyncedSampleIDs(matching ids: [UUID]) async throws -> Set<UUID>
    func markSamplesSynced(ids: [UUID]) async throws
    func samples(hostID: UUID, since: Date, limit: Int) async -> [PingResult]
    func latestSamples(hostID: UUID, since: Date, limit: Int) async -> [PingResult]
    func latestSamples(hostIDs: [UUID], since: Date, limitPerHost: Int) async -> [UUID: [PingResult]]
    func weeklyDigestSamples(hostIDs: [UUID], since: Date, through: Date) async -> [HistoryWeeklyDigestSample]
    func weeklyDigestSampleStream(
        hostIDs: [UUID],
        since: Date,
        through: Date
    ) -> AsyncStream<HistoryWeeklyDigestSample>
    /// Reads the weekly digest window, passing each sample to `onSample`, and
    /// returns only once the store has finished the read. Unlike the stream,
    /// a cancelled caller still waits for the underlying read to return, so a
    /// caller can bound how many reads actually run at once.
    func forEachWeeklyDigestSample(
        hostIDs: [UUID],
        since: Date,
        through: Date,
        onSample: @escaping @Sendable (HistoryWeeklyDigestSample) -> Void
    ) async
    func historyRevision() async -> UInt64
    /// Changes only when existing digest input may have been removed or replaced.
    /// Append-only writes intentionally leave this value unchanged so consumers can
    /// reuse an already-loaded prefix and query only the new tail.
    func historyMutationRevision() async -> UInt64
    func exportSamples(host: HostConfig, since: Date, format: HistoryExportFormat, to url: URL) async throws -> Int
    /// IDs of stored samples older than `cutoff` (oldest first, capped).
    /// Sync layers use this to propagate prune to CloudKit (deleteAll is
    /// intentionally local-only — see CloudSyncingHistoryStore); the
    /// default implementation returns [] for stores that cannot enumerate.
    /// Supported enumeration throws on failure so a mirrored prune can retain
    /// rows instead of treating a failed read as the end of its deletion set.
    func sampleIDs(olderThan cutoff: Date, limit: Int) async throws -> [UUID]
    func prune(olderThan cutoff: Date) async
    func deleteAll() async
}

enum SQLiteHistoryTransactionEvent: Equatable, Sendable {
    case beginImmediate
    case commit
    case rollback
}

private enum SQLiteHistoryTestingError: Error {
    case forcedRemoteUpsertChunkFailure
}

public extension PingHistoryStore {
    func append(_ results: [PingResult]) async {
        for result in results {
            await append(result)
        }
    }

    func appendAndWait(_ results: [PingResult]) async throws {
        await append(results)
    }

    func upsertRemoteSamples(_ results: [PingResult]) async throws {
        try await appendAndWait(results)
    }

    func deleteSamples(ids: [UUID]) async throws {}

    func sampleIDs(olderThan cutoff: Date, limit: Int) async throws -> [UUID] { [] }

    func unsyncedSamples(limit: Int) async throws -> [PingResult] { [] }

    /// Compatibility for lightweight stores with their own queue ordering.
    /// Persistent stores should implement indexed pagination and ID lookup.
    func unsyncedSamples(limit: Int, after cursor: PingHistoryOutboxCursor?) async throws -> [PingResult] {
        guard limit > 0 else { return [] }
        guard let cursor else { return try await unsyncedSamples(limit: limit) }
        let samples = try await unsyncedSamples(limit: Int.max)
        if let index = samples.firstIndex(where: { $0.id == cursor.id }) {
            return Array(samples.dropFirst(index + 1).prefix(limit))
        }
        return Array(samples.lazy.filter {
            $0.timestamp < cursor.timestamp ||
                ($0.timestamp == cursor.timestamp && $0.id.uuidString < cursor.id.uuidString)
        }.prefix(limit))
    }

    func unsyncedSampleIDs(matching ids: [UUID]) async throws -> Set<UUID> {
        guard !ids.isEmpty else { return [] }
        let candidates = Set(ids)
        return Set(try await unsyncedSamples(limit: Int.max).lazy.map(\.id)).intersection(candidates)
    }

    func markSamplesSynced(ids: [UUID]) async throws {}

    func weeklyDigestSamples(
        hostIDs: [UUID],
        since: Date,
        through: Date
    ) async -> [HistoryWeeklyDigestSample] {
        var inputs: [HistoryWeeklyDigestSample] = []
        for hostID in Set(hostIDs) {
            let samples = await latestSamples(hostID: hostID, since: since, limit: Int.max)
            inputs.append(contentsOf: samples.lazy
                .filter { $0.timestamp <= through }
                .map(HistoryWeeklyDigestSample.init))
        }
        return inputs.sorted(by: HistoryWeeklyDigestSample.isOrderedBefore)
    }

    func latestSamples(
        hostIDs: [UUID],
        since: Date,
        limitPerHost: Int
    ) async -> [UUID: [PingResult]] {
        var result: [UUID: [PingResult]] = [:]
        for hostID in Set(hostIDs) {
            result[hostID] = await latestSamples(hostID: hostID, since: since, limit: limitPerHost)
        }
        return result
    }

    func forEachWeeklyDigestSample(
        hostIDs: [UUID],
        since: Date,
        through: Date,
        onSample: @escaping @Sendable (HistoryWeeklyDigestSample) -> Void
    ) async {
        let samples = await weeklyDigestSamples(hostIDs: hostIDs, since: since, through: through)
        for sample in samples where !Task.isCancelled {
            onSample(sample)
        }
    }

    func weeklyDigestSampleStream(
        hostIDs: [UUID],
        since: Date,
        through: Date
    ) -> AsyncStream<HistoryWeeklyDigestSample> {
        AsyncStream { continuation in
            let task = Task {
                let samples = await weeklyDigestSamples(
                    hostIDs: hostIDs,
                    since: since,
                    through: through
                )
                for sample in samples where !Task.isCancelled {
                    continuation.yield(sample)
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func historyRevision() async -> UInt64 { 0 }
    func historyMutationRevision() async -> UInt64 { 0 }

    func exportSamples(host: HostConfig, since: Date, format: HistoryExportFormat, to url: URL) async throws -> Int {
        let exportedSamples = await samples(hostID: host.id, since: since, limit: 100_000)
        try HistoryExporter.write(samples: exportedSamples, host: host, format: format, to: url)
        return exportedSamples.count
    }
}

public final class SQLiteHistoryStore: PingHistoryStore, CloudSyncHistoryMetadataStoring, @unchecked Sendable {
    private let worker: SQLiteHistoryWorker

    public init(url: URL, retention: Duration = .days(7), logger: (@Sendable (String) -> Void)? = nil) {
        self.worker = SQLiteHistoryWorker(url: url, retention: retention, logger: logger)
    }

    init(
        url: URL,
        retention: Duration = .days(7),
        logger: (@Sendable (String) -> Void)? = nil,
        sqliteVariableNumberLimitForTesting: Int
    ) {
        self.worker = SQLiteHistoryWorker(
            url: url,
            retention: retention,
            logger: logger,
            sqliteVariableNumberLimitOverride: sqliteVariableNumberLimitForTesting
        )
    }

    init(
        url: URL,
        retention: Duration = .days(7),
        logger: (@Sendable (String) -> Void)? = nil,
        transactionObserverForTesting: @escaping @Sendable (SQLiteHistoryTransactionEvent) -> Void
    ) {
        self.worker = SQLiteHistoryWorker(
            url: url,
            retention: retention,
            logger: logger,
            transactionObserver: transactionObserverForTesting
        )
    }

    init(
        url: URL,
        retention: Duration = .days(7),
        logger: (@Sendable (String) -> Void)? = nil,
        columnMigrationHookForTesting: @escaping @Sendable (String, String) -> Void
    ) {
        self.worker = SQLiteHistoryWorker(
            url: url,
            retention: retention,
            logger: logger,
            columnMigrationHookForTesting: columnMigrationHookForTesting
        )
    }

    init(
        url: URL,
        retention: Duration = .days(7),
        logger: (@Sendable (String) -> Void)? = nil,
        remoteUpsertChunkSizeForTesting: Int,
        failingRemoteUpsertChunkForTesting: Int? = nil,
        transactionObserverForTesting: @escaping @Sendable (SQLiteHistoryTransactionEvent) -> Void
    ) {
        self.worker = SQLiteHistoryWorker(
            url: url,
            retention: retention,
            logger: logger,
            transactionObserver: transactionObserverForTesting,
            remoteUpsertChunkSize: remoteUpsertChunkSizeForTesting,
            failingRemoteUpsertChunk: failingRemoteUpsertChunkForTesting
        )
    }

    public static func defaultURL(appName: String = "PingScope") throws -> URL {
        let base = try FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        let directory = base.appendingPathComponent(appName, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent("History.sqlite")
    }

    public func append(_ result: PingResult) async {
        await worker.append(result)
    }

    public func append(_ results: [PingResult]) async {
        await worker.append(results)
    }

    public func appendAndWait(_ results: [PingResult]) async throws {
        try await worker.appendAndWait(results)
    }

    public func upsertRemoteSamples(_ results: [PingResult]) async throws {
        try await worker.upsertRemoteSamples(results)
    }

    public func deleteSamples(ids: [UUID]) async throws {
        try await worker.deleteSamples(ids: ids)
    }

    public func unsyncedSamples(limit: Int) async throws -> [PingResult] {
        try await worker.unsyncedSamples(limit: limit)
    }

    public func unsyncedSamples(limit: Int, after cursor: PingHistoryOutboxCursor?) async throws -> [PingResult] {
        try await worker.unsyncedSamples(limit: limit, after: cursor)
    }

    public func unsyncedSampleIDs(matching ids: [UUID]) async throws -> Set<UUID> {
        try await worker.unsyncedSampleIDs(matching: ids)
    }

    public func markSamplesSynced(ids: [UUID]) async throws {
        try await worker.markSamplesSynced(ids: ids)
    }

    public func samples(hostID: UUID, since: Date, limit: Int = 10_000) async -> [PingResult] {
        await worker.samples(hostID: hostID, since: since, limit: limit)
    }

    public func latestSamples(hostID: UUID, since: Date, limit: Int) async -> [PingResult] {
        await worker.latestSamples(hostID: hostID, since: since, limit: limit)
    }

    public func latestSamples(
        hostIDs: [UUID],
        since: Date,
        limitPerHost: Int
    ) async -> [UUID: [PingResult]] {
        await worker.latestSamples(hostIDs: hostIDs, since: since, limitPerHost: limitPerHost)
    }

    public func weeklyDigestSamples(
        hostIDs: [UUID],
        since: Date,
        through: Date
    ) async -> [HistoryWeeklyDigestSample] {
        await worker.weeklyDigestSamples(hostIDs: hostIDs, since: since, through: through)
    }

    public func weeklyDigestSampleStream(
        hostIDs: [UUID],
        since: Date,
        through: Date
    ) -> AsyncStream<HistoryWeeklyDigestSample> {
        worker.weeklyDigestSampleStream(hostIDs: hostIDs, since: since, through: through)
    }

    public func forEachWeeklyDigestSample(
        hostIDs: [UUID],
        since: Date,
        through: Date,
        onSample: @escaping @Sendable (HistoryWeeklyDigestSample) -> Void
    ) async {
        await worker.forEachWeeklyDigestSample(hostIDs: hostIDs, since: since, through: through, onSample: onSample)
    }

    public func historyRevision() async -> UInt64 {
        await worker.historyRevision()
    }

    public func historyMutationRevision() async -> UInt64 {
        await worker.historyMutationRevision()
    }

    public func exportSamples(host: HostConfig, since: Date, format: HistoryExportFormat, to url: URL) async throws -> Int {
        try await worker.exportSamples(host: host, since: since, format: format, to: url)
    }

    public func sampleIDs(olderThan cutoff: Date, limit: Int) async throws -> [UUID] {
        try await worker.sampleIDs(olderThan: cutoff, limit: limit)
    }

    /// Installs the handler fired after append-driven retention pruning
    /// commits (see worker documentation). Sync compositions use this to
    /// mirror retention deletions to CloudKit.
    public func setRetentionPruneHandler(
        shouldMirrorDeletions: @escaping @Sendable () -> Bool = { true },
        _ handler: (@Sendable ([UUID]) async -> Void)?
    ) {
        worker.setRetentionPruneHandler(shouldMirrorDeletions: shouldMirrorDeletions, handler)
    }

    public func prune(olderThan cutoff: Date) async {
        await worker.prune(olderThan: cutoff)
    }

    public func deleteAll() async {
        await worker.deleteAll()
    }

    public func pendingSampleDeletions() async throws -> Set<UUID> {
        Set(try await worker.pendingSampleDeletionBatch(limit: Int.max))
    }

    public func pendingSampleDeletionBatch(limit: Int) async throws -> [UUID] {
        try await worker.pendingSampleDeletionBatch(limit: limit)
    }

    public func pendingSampleDeletionBatch(limit: Int, after id: UUID?) async throws -> [UUID] {
        try await worker.pendingSampleDeletionBatch(limit: limit, after: id)
    }

    public func pendingSampleDeletions(matching ids: [UUID]) async throws -> Set<UUID> {
        try await worker.pendingSampleDeletions(matching: ids)
    }

    public func markPendingSampleDeletions(_ ids: [UUID]) async {
        await worker.markPendingSampleDeletions(ids)
    }

    public func confirmSampleDeletions(_ ids: [UUID]) async throws {
        try await worker.confirmSampleDeletions(ids)
    }

    public func deleteSamplesAndMarkPendingDeletions(ids: [UUID]) async throws {
        try await worker.deleteSamples(ids: ids, markPendingDeletions: true)
    }

    public func rejectedHostVersionReceipt(
        hostID: UUID, wireModifiedAt: Date, receivedAtIfNew: Date?
    ) async throws -> Date? {
        try await worker.rejectedHostVersionReceipt(
            hostID: hostID, wireModifiedAt: wireModifiedAt, receivedAtIfNew: receivedAtIfNew
        )
    }

    public func removeRejectedHostVersions(hostID: UUID) async throws {
        try await worker.removeRejectedHostVersions(hostID: hostID)
    }
}

private final class SQLiteHistoryWorker: @unchecked Sendable {
    /// Upper bound for a stored latency value; larger REALs are treated as corrupt.
    static let maxStoredLatencyMilliseconds: Double = 3_600_000
    private let queue: DispatchQueue
    private let url: URL
    private let retention: Duration
    private let logger: (@Sendable (String) -> Void)?
    private let connection = SQLiteConnection()
    // Mirror the CloudKit coding context so non-finite Starlink floats
    // round-trip instead of silently nulling metadata_json on write.
    private let metadataEncoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.nonConformingFloatEncodingStrategy = .convertToString(
            positiveInfinity: "+Infinity",
            negativeInfinity: "-Infinity",
            nan: "NaN"
        )
        return encoder
    }()
    private let metadataDecoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.nonConformingFloatDecodingStrategy = .convertFromString(
            positiveInfinity: "+Infinity",
            negativeInfinity: "-Infinity",
            nan: "NaN"
        )
        return decoder
    }()
    private let pruneInterval: TimeInterval = 60
    private var lastPruneAttempt: Date?
    private var statementCache: [String: OpaquePointer] = [:]
    private var revision: UInt64 = 0
    private var mutationRevision: UInt64 = 0
    private let sqliteVariableNumberLimitOverride: Int?
    private let transactionObserver: (@Sendable (SQLiteHistoryTransactionEvent) -> Void)?
    private let columnMigrationHookForTesting: (@Sendable (String, String) -> Void)?
    /// Fired (detached) after append-driven retention pruning commits, with
    /// the IDs that were pruned. Lets sync layers mirror retention deletions
    /// to CloudKit. Explicit prune() does not fire it (the syncing wrapper
    /// propagates those itself). Set via setRetentionPruneHandler.
    private var retentionPruneHandler: (@Sendable ([UUID]) async -> Void)?
    private var shouldMirrorRetentionDeletions: @Sendable () -> Bool = { false }
    private let remoteUpsertChunkSize: Int
    private let failingRemoteUpsertChunk: Int?

    init(
        url: URL,
        retention: Duration = .days(7),
        logger: (@Sendable (String) -> Void)? = nil,
        sqliteVariableNumberLimitOverride: Int? = nil,
        transactionObserver: (@Sendable (SQLiteHistoryTransactionEvent) -> Void)? = nil,
        columnMigrationHookForTesting: (@Sendable (String, String) -> Void)? = nil,
        remoteUpsertChunkSize: Int = 500,
        failingRemoteUpsertChunk: Int? = nil
    ) {
        self.queue = DispatchQueue(label: "PingScope.SQLiteHistoryStore.\(UUID().uuidString)", qos: .utility)
        self.url = url
        self.logger = logger
        // A zero/negative retention would wipe history on first prune. Fall
        // back to the default 7-day window and log the invalid value rather
        // than clamping to a tiny floor that still deletes nearly everything.
        if retention <= .zero {
            logger?("invalid history retention \(retention); using default 7 days")
            self.retention = .days(7)
        } else {
            self.retention = retention
        }
        self.sqliteVariableNumberLimitOverride = sqliteVariableNumberLimitOverride
        self.transactionObserver = transactionObserver
        self.columnMigrationHookForTesting = columnMigrationHookForTesting
        self.remoteUpsertChunkSize = max(1, remoteUpsertChunkSize)
        self.failingRemoteUpsertChunk = failingRemoteUpsertChunk
    }

    deinit {
        finalizeCachedStatements()
    }

    func setRetentionPruneHandler(
        shouldMirrorDeletions: @escaping @Sendable () -> Bool,
        _ handler: (@Sendable ([UUID]) async -> Void)?
    ) {
        queue.sync {
            retentionPruneHandler = handler
            shouldMirrorRetentionDeletions = shouldMirrorDeletions
        }
    }

    func append(_ result: PingResult) async {
        await append([result])
    }

    func append(_ results: [PingResult]) async {
        do {
            try await appendAndWait(results)
        } catch {
            logger?("history append failed: \(error)")
        }
    }

    func appendAndWait(_ results: [PingResult]) async throws {
        try await performWithSQLiteRetry {
            try self.appendAndWaitSync(results)
        }
    }

    private func appendAndWaitSync(_ results: [PingResult]) throws {
        guard !results.isEmpty else { return }
        try openIfNeeded()
        var pruneAttemptTimestamp: Date?
        var prunedIDs: [UUID] = []
        var prunedRowCount = 0
        try withImmediateTransaction {
            let newestTimestamp = try insertRows(results, synced: false, replacingExisting: false)
            if let newestTimestamp,
               shouldPrune(at: newestTimestamp) {
                // Clamp to the wall clock so a single future-stamped sample (forward
                // clock jump, bad NTP) cannot drag the cutoff forward and wipe every
                // host's recent history. Backfilled rows older than this retention
                // cutoff remain eligible for pruning, except for IDs explicitly
                // delivered in this batch. CloudKit can legitimately backfill
                // older samples, so those rows must survive their insert transaction.
                let pruneAnchor = min(newestTimestamp, Date())
                let prune = try pruneSync(
                    olderThan: pruneAnchor.addingTimeInterval(-retention.seconds),
                    excludingIDs: results.map(\.id)
                )
                prunedIDs = prune.ids
                prunedRowCount = prune.deletedCount
                // Clamped anchor, not the raw sample timestamp: storing a
                // future newestTimestamp here would stall `shouldPrune`
                // until the wall clock caught up (process lifetime).
                pruneAttemptTimestamp = pruneAnchor
            }
        }
        // PASSIVE does not wait on readers in other processes or force an
        // fsync like TRUNCATE; only run it when expired rows were reclaimed.
        // It must run after the transaction commits (checkpointing inside a
        // write transaction is not valid).
        if prunedRowCount > 0 {
            _ = try? execute("PRAGMA wal_checkpoint(PASSIVE);")
        }
        revision &+= 1
        if let pruneAttemptTimestamp {
            mutationRevision &+= 1
            lastPruneAttempt = pruneAttemptTimestamp
        }
        if !prunedIDs.isEmpty, let retentionPruneHandler {
            let handler = retentionPruneHandler
            let ids = prunedIDs
            Task.detached { await handler(ids) }
        }
    }

    func upsertRemoteSamples(_ results: [PingResult]) async throws {
        guard !results.isEmpty else { return }
        var chunkIndex = 0
        for startIndex in stride(from: 0, to: results.count, by: remoteUpsertChunkSize) {
            let endIndex = min(results.count, startIndex + remoteUpsertChunkSize)
            let chunk = Array(results[startIndex..<endIndex])
            let currentChunkIndex = chunkIndex
            try await performWithSQLiteRetry {
                if self.failingRemoteUpsertChunk == currentChunkIndex {
                    throw SQLiteHistoryTestingError.forcedRemoteUpsertChunkFailure
                }
                try self.openIfNeeded()
                try self.insert(chunk, synced: true, replacingExisting: true)
                self.revision &+= 1
                self.mutationRevision &+= 1
            }
            chunkIndex += 1
        }
    }

    func unsyncedSamples(limit: Int, after cursor: PingHistoryOutboxCursor? = nil) async throws -> [PingResult] {
        try await performWithSQLiteRetry {
            try self.openIfNeeded()
            return try self.queryUnsynced(limit: max(1, limit), after: cursor)
        }
    }

    func unsyncedSampleIDs(matching ids: [UUID]) async throws -> Set<UUID> {
        guard !ids.isEmpty else { return [] }
        return try await performWithSQLiteRetry {
            try self.openIfNeeded()
            let json = String(decoding: try self.metadataEncoder.encode(ids.map(\.uuidString)), as: UTF8.self)
            return try self.withStatement(
                "SELECT id FROM ping_samples WHERE synced = 0 AND id IN (SELECT value FROM json_each(?));"
            ) { statement in
                self.bindText(json, to: 1, in: statement)
                return Set(try self.sampleDeletionIDs(from: statement))
            }
        }
    }

    func markSamplesSynced(ids: [UUID]) async throws {
        guard !ids.isEmpty else { return }
        try await performWithSQLiteRetry {
            try self.openIfNeeded()
            try self.withImmediateTransaction {
                try self.executeIDBatches(ids: ids) { placeholders in
                    "UPDATE ping_samples SET synced = 1 WHERE id IN (\(placeholders));"
                }
            }
        }
    }

    func samples(hostID: UUID, since: Date, limit: Int = 10_000) async -> [PingResult] {
        do {
            return try await performWithSQLiteRetry {
                try self.openIfNeeded()
                return try self.query(hostID: hostID, since: since, limit: max(1, limit))
            }
        } catch {
            logger?("history query failed: \(error)")
            return []
        }
    }

    func latestSamples(hostID: UUID, since: Date, limit: Int) async -> [PingResult] {
        do {
            return try await performWithSQLiteRetry {
                try self.openIfNeeded()
                return try self.queryLatest(hostID: hostID, since: since, limit: max(1, limit))
            }
        } catch {
            logger?("history latest query failed: \(error)")
            return []
        }
    }

    func latestSamples(
        hostIDs: [UUID],
        since: Date,
        limitPerHost: Int
    ) async -> [UUID: [PingResult]] {
        let uniqueHostIDs = Array(Set(hostIDs)).sorted { $0.uuidString < $1.uuidString }
        guard !uniqueHostIDs.isEmpty else { return [:] }
        do {
            return try await performWithSQLiteRetry {
                try self.openIfNeeded()
                return try self.queryLatest(
                    hostIDs: uniqueHostIDs,
                    since: since,
                    limitPerHost: max(1, limitPerHost)
                )
            }
        } catch {
            logger?("history batched latest query failed: \(error)")
            return [:]
        }
    }

    func weeklyDigestSamples(
        hostIDs: [UUID],
        since: Date,
        through: Date
    ) async -> [HistoryWeeklyDigestSample] {
        let uniqueHostIDs = Array(Set(hostIDs)).sorted { $0.uuidString < $1.uuidString }
        guard !uniqueHostIDs.isEmpty else { return [] }
        do {
            return try await performWithSQLiteRetry {
                try self.openIfNeeded()
                guard let db = self.connection.db else {
                    throw SQLiteHistoryError.openFailed(message: "database is not open")
                }
                if let override = self.sqliteVariableNumberLimitOverride {
                    let priorLimit = sqlite3_limit(db, SQLITE_LIMIT_VARIABLE_NUMBER, Int32(max(3, override)))
                    defer { sqlite3_limit(db, SQLITE_LIMIT_VARIABLE_NUMBER, priorLimit) }
                    return try self.queryWeeklyDigestSamples(
                        hostIDs: uniqueHostIDs,
                        since: since,
                        through: through
                    )
                }
                return try self.queryWeeklyDigestSamples(
                    hostIDs: uniqueHostIDs,
                    since: since,
                    through: through
                )
            }
        } catch {
            logger?("history weekly digest query failed: \(error)")
            return []
        }
    }

    func weeklyDigestSampleStream(
        hostIDs: [UUID],
        since: Date,
        through: Date
    ) -> AsyncStream<HistoryWeeklyDigestSample> {
        let uniqueHostIDs = Array(Set(hostIDs)).sorted { $0.uuidString < $1.uuidString }
        guard !uniqueHostIDs.isEmpty else {
            return AsyncStream { $0.finish() }
        }
        return AsyncStream { continuation in
            let task = Task {
                await self.forEachWeeklyDigestSample(
                    hostIDs: uniqueHostIDs,
                    since: since,
                    through: through,
                    onSample: { continuation.yield($0) }
                )
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func forEachWeeklyDigestSample(
        hostIDs: [UUID],
        since: Date,
        through: Date,
        onSample: @escaping @Sendable (HistoryWeeklyDigestSample) -> Void
    ) async {
        let uniqueHostIDs = Array(Set(hostIDs)).sorted { $0.uuidString < $1.uuidString }
        guard !uniqueHostIDs.isEmpty else { return }
        do {
            try await performWithSQLiteRetry {
                try self.openIfNeeded()
                guard let db = self.connection.db else {
                    throw SQLiteHistoryError.openFailed(message: "database is not open")
                }
                if let override = self.sqliteVariableNumberLimitOverride {
                    let priorLimit = sqlite3_limit(
                        db,
                        SQLITE_LIMIT_VARIABLE_NUMBER,
                        Int32(max(3, override))
                    )
                    defer { sqlite3_limit(db, SQLITE_LIMIT_VARIABLE_NUMBER, priorLimit) }
                    try self.streamWeeklyDigestSamples(
                        hostIDs: uniqueHostIDs,
                        since: since,
                        through: through,
                        onSample: onSample
                    )
                } else {
                    try self.streamWeeklyDigestSamples(
                        hostIDs: uniqueHostIDs,
                        since: since,
                        through: through,
                        onSample: onSample
                    )
                }
            }
        } catch {
            logger?("history weekly digest stream failed: \(error)")
        }
    }

    func historyRevision() async -> UInt64 {
        (try? await perform { self.revision }) ?? 0
    }

    func historyMutationRevision() async -> UInt64 {
        (try? await perform { self.mutationRevision }) ?? 0
    }

    func exportSamples(host: HostConfig, since: Date, format: HistoryExportFormat, to url: URL) async throws -> Int {
        try await performWithSQLiteRetry {
            try self.openIfNeeded()
            return try HistoryExporter.writeStreaming(
                host: host,
                format: format,
                sampleCount: nil,
                to: url
            ) { writer in
                try self.streamSamples(hostID: host.id, since: since, to: writer)
            }
        }
    }

    func sampleIDs(olderThan cutoff: Date, limit: Int) async throws -> [UUID] {
        guard limit > 0 else { return [] }
        do {
            return try await performWithSQLiteRetry {
                try self.openIfNeeded()
                var ids: [UUID] = []
                try self.withStatement(
                    "SELECT id FROM ping_samples WHERE timestamp < ? ORDER BY timestamp ASC, id ASC LIMIT ?;"
                ) { statement in
                    sqlite3_bind_double(statement, 1, cutoff.timeIntervalSince1970)
                    sqlite3_bind_int(statement, 2, Int32(min(limit, 100_000)))
                    while true {
                        let result = sqlite3_step(statement)
                        if result == SQLITE_DONE { break }
                        guard result == SQLITE_ROW else {
                            throw self.sqliteError(.stepFailed, code: result)
                        }
                        if let text = self.text(at: 0, in: statement), let id = UUID(uuidString: text) {
                            ids.append(id)
                        }
                    }
                }
                return ids
            }
        } catch {
            logger?("history sampleID query failed: \(error)")
            throw error
        }
    }

    func prune(olderThan cutoff: Date) async {
        do {
            try await performWithSQLiteRetry {
                try self.openIfNeeded()
                // Keep pending cloud deletions and the rows they replace atomic.
                var deletedCount = 0
                try self.withImmediateTransaction {
                    deletedCount = try self.pruneSync(olderThan: cutoff, collectIDsForHandler: false).deletedCount
                }
                // PASSIVE does not wait on readers in other processes or
                // force an fsync like TRUNCATE; only run it when the DELETE
                // actually reclaimed rows.
                if deletedCount > 0 {
                    _ = try? self.execute("PRAGMA wal_checkpoint(PASSIVE);")
                }
                self.lastPruneAttempt = Date()
                self.revision &+= 1
                self.mutationRevision &+= 1
            }
        } catch {
            logger?("history prune failed: \(error)")
            return
        }
    }

    func deleteAll() async {
        do {
            try await performWithSQLiteRetry {
                try self.openIfNeeded()
                try self.execute("DELETE FROM ping_samples;")
                self.revision &+= 1
                self.mutationRevision &+= 1
            }
        } catch {
            logger?("history delete failed: \(error)")
            return
        }
    }

    func pendingSampleDeletionBatch(limit: Int) async throws -> [UUID] {
        guard limit > 0 else { return [] }
        return try await performWithSQLiteRetry {
            try self.openIfNeeded()
            return try self.withStatement("SELECT id FROM pending_sample_deletions ORDER BY rowid ASC LIMIT ?;") { statement in
                sqlite3_bind_int64(statement, 1, Int64(limit))
                return try self.sampleDeletionIDs(from: statement)
            }
        }
    }

    func pendingSampleDeletionBatch(limit: Int, after id: UUID?) async throws -> [UUID] {
        guard limit > 0 else { return [] }
        return try await performWithSQLiteRetry {
            try self.openIfNeeded()
            // The primary-key order survives acknowledgement of the cursor
            // row and lets a drain advance past unconfirmed tombstones.
            let sql = id == nil
                ? "SELECT id FROM pending_sample_deletions ORDER BY id ASC LIMIT ?;"
                : "SELECT id FROM pending_sample_deletions WHERE id > ? ORDER BY id ASC LIMIT ?;"
            return try self.withStatement(sql) { statement in
                if let id {
                    self.bindText(id.uuidString, to: 1, in: statement)
                    sqlite3_bind_int64(statement, 2, Int64(limit))
                } else {
                    sqlite3_bind_int64(statement, 1, Int64(limit))
                }
                return try self.sampleDeletionIDs(from: statement)
            }
        }
    }

    func pendingSampleDeletions(matching ids: [UUID]) async throws -> Set<UUID> {
        try await performWithSQLiteRetry {
            try self.openIfNeeded()
            return try self.pendingSampleDeletionsSync(matching: ids)
        }
    }

    private func pendingSampleDeletionsSync(matching ids: [UUID]) throws -> Set<UUID> {
        guard !ids.isEmpty else { return [] }
        let json = String(decoding: try metadataEncoder.encode(ids.map(\.uuidString)), as: UTF8.self)
        return try withStatement("SELECT id FROM pending_sample_deletions WHERE id IN (SELECT value FROM json_each(?));") { statement in
            bindText(json, to: 1, in: statement)
            return Set(try sampleDeletionIDs(from: statement))
        }
    }

    private func sampleDeletionIDs(from statement: OpaquePointer) throws -> [UUID] {
        var ids: [UUID] = []
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { return ids }
            guard result == SQLITE_ROW else { throw sqliteError(.stepFailed, code: result) }
            if let text = text(at: 0, in: statement), let id = UUID(uuidString: text) { ids.append(id) }
        }
    }

    func markPendingSampleDeletions(_ ids: [UUID]) async {
        guard !ids.isEmpty else { return }
        do {
            try await performWithSQLiteRetry {
                try self.openIfNeeded()
                try self.withImmediateTransaction {
                    try self.markPendingSampleDeletionsSync(ids)
                }
            }
        } catch {
            logger?("pending sample deletion mark failed: \(error)")
        }
    }

    func confirmSampleDeletions(_ ids: [UUID]) async throws {
        guard !ids.isEmpty else { return }
        try await performWithSQLiteRetry {
            try self.openIfNeeded()
            try self.withImmediateTransaction {
                try self.executeIDBatches(ids: ids) { placeholders in
                    "DELETE FROM pending_sample_deletions WHERE id IN (\(placeholders));"
                }
            }
        }
    }

    private func markPendingSampleDeletionsSync(_ ids: [UUID]) throws {
        try withStatement("INSERT OR IGNORE INTO pending_sample_deletions (id) VALUES (?);") { statement in
            for id in ids {
                bindText(id.uuidString, to: 1, in: statement)
                let result = sqlite3_step(statement)
                guard result == SQLITE_DONE else { throw sqliteError(.stepFailed, code: result) }
                sqlite3_reset(statement)
                sqlite3_clear_bindings(statement)
            }
        }
    }

    func rejectedHostVersionReceipt(
        hostID: UUID, wireModifiedAt: Date, receivedAtIfNew: Date?
    ) async throws -> Date? {
        try await performWithSQLiteRetry {
            try self.openIfNeeded()
            if let receivedAtIfNew {
                try self.withStatement("""
                    INSERT OR IGNORE INTO rejected_host_versions (host_id, wire_modified_at, received_at)
                    VALUES (?, ?, ?);
                    """) { statement in
                    self.bindText(hostID.uuidString, to: 1, in: statement)
                    sqlite3_bind_double(statement, 2, wireModifiedAt.timeIntervalSince1970)
                    sqlite3_bind_double(statement, 3, receivedAtIfNew.timeIntervalSince1970)
                    let result = sqlite3_step(statement)
                    guard result == SQLITE_DONE else { throw self.sqliteError(.stepFailed, code: result) }
                }
            }
            return try self.withStatement("""
                SELECT received_at FROM rejected_host_versions WHERE host_id = ? AND wire_modified_at = ?;
                """) { statement in
                self.bindText(hostID.uuidString, to: 1, in: statement)
                sqlite3_bind_double(statement, 2, wireModifiedAt.timeIntervalSince1970)
                let result = sqlite3_step(statement)
                if result == SQLITE_DONE { return nil }
                guard result == SQLITE_ROW else { throw self.sqliteError(.stepFailed, code: result) }
                return Date(timeIntervalSince1970: sqlite3_column_double(statement, 0))
            }
        }
    }

    func removeRejectedHostVersions(hostID: UUID) async throws {
        try await performWithSQLiteRetry {
            try self.openIfNeeded()
            try self.withStatement("DELETE FROM rejected_host_versions WHERE host_id = ?;") { statement in
                self.bindText(hostID.uuidString, to: 1, in: statement)
                let result = sqlite3_step(statement)
                guard result == SQLITE_DONE else { throw self.sqliteError(.stepFailed, code: result) }
            }
        }
    }

    func deleteSamples(ids: [UUID], markPendingDeletions: Bool = false) async throws {
        guard !ids.isEmpty else { return }
        try await performWithSQLiteRetry {
            try self.openIfNeeded()
            try self.withImmediateTransaction {
                if markPendingDeletions { try self.markPendingSampleDeletionsSync(ids) }
                try self.executeIDBatches(ids: ids) { placeholders in
                    "DELETE FROM ping_samples WHERE id IN (\(placeholders));"
                }
            }
            self.revision &+= 1
            self.mutationRevision &+= 1
        }
    }

    private func perform<T: Sendable>(_ operation: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do {
                    continuation.resume(returning: try operation())
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private func performWithSQLiteRetry<T: Sendable>(
        _ operation: @escaping @Sendable () throws -> T
    ) async throws -> T {
        var lastError: Error?
        for attempt in 0..<3 {
            do {
                return try await perform(operation)
            } catch {
                lastError = error
                guard isTransientSQLiteError(error), attempt < 2 else { break }
                let backoffMilliseconds = Double(50 * (1 << attempt)) + Double.random(in: 0...25)
                try await Task.sleep(nanoseconds: UInt64(backoffMilliseconds * 1_000_000))
            }
        }
        throw lastError ?? SQLiteHistoryError.openFailed(message: "unknown SQLite retry failure")
    }

    private func openIfNeeded() throws {
        guard connection.db == nil else { return }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var opened: OpaquePointer?
        // NOMUTEX is safe because this handle is confined to SQLiteHistoryWorker's serial queue.
        // Do not share connection.db across queues without restoring SQLite serialization.
        guard sqlite3_open_v2(url.path, &opened, SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK,
              let handle = opened else {
            // SQLite returns a handle even on failure so the error message can be
            // read; it must still be closed or every failed open leaks a connection.
            let message = opened.map(Self.errorMessage) ?? "unable to open database"
            if let opened {
                sqlite3_close(opened)
            }
            throw SQLiteHistoryError.openFailed(message: message)
        }
        connection.db = handle
        do {
            sqlite3_busy_timeout(handle, 2_000)
            try execute("PRAGMA journal_mode=WAL;")
            // synchronous=NORMAL trades a power-loss durability window for
            // speed (documented SQLite tradeoff; app crash/kill is safe).
            try execute("PRAGMA synchronous=NORMAL;")
            try execute("PRAGMA journal_size_limit=8388608;")
            try execute("""
            CREATE TABLE IF NOT EXISTS ping_samples (
                id TEXT PRIMARY KEY,
                host_id TEXT NOT NULL,
                address TEXT NOT NULL,
                method TEXT NOT NULL,
                port INTEGER,
                timestamp REAL NOT NULL,
                latency_ms REAL,
                failure_reason TEXT,
                metadata_note TEXT,
                metadata_json TEXT
            );
            """)
            try addColumnIfNeeded(table: "ping_samples", column: "metadata_json", definition: "TEXT")
            try addColumnIfNeeded(table: "ping_samples", column: "latitude", definition: "REAL")
            try addColumnIfNeeded(table: "ping_samples", column: "longitude", definition: "REAL")
            try addColumnIfNeeded(table: "ping_samples", column: "horizontal_accuracy", definition: "REAL")
            try addColumnIfNeeded(table: "ping_samples", column: "network_name", definition: "TEXT")
            try addColumnIfNeeded(table: "ping_samples", column: "network_interface", definition: "TEXT")
            try addColumnIfNeeded(table: "ping_samples", column: "network_interface_top", definition: "TEXT")
            try addColumnIfNeeded(table: "ping_samples", column: "network_name_top", definition: "TEXT")
            try addColumnIfNeeded(table: "ping_samples", column: "is_vpn", definition: "INTEGER")
            try addColumnIfNeeded(table: "ping_samples", column: "synced", definition: "INTEGER NOT NULL DEFAULT 0")
            // ping_samples_host_time was a redundant prefix of host_time_id;
            // drop it from existing databases (new ones never create it).
            try execute("DROP INDEX IF EXISTS ping_samples_host_time;")
            try execute("CREATE INDEX IF NOT EXISTS ping_samples_host_time_id ON ping_samples(host_id, timestamp, id);")
            try execute("CREATE INDEX IF NOT EXISTS ping_samples_timestamp ON ping_samples(timestamp);")
            try execute("CREATE INDEX IF NOT EXISTS ping_samples_unsynced_time_id ON ping_samples(synced, timestamp DESC, id DESC);")
            try execute("DROP INDEX IF EXISTS ping_samples_unsynced_time;")
            try execute("""
            CREATE TABLE IF NOT EXISTS pending_sample_deletions (
                id TEXT PRIMARY KEY
            );
            """)
            try execute("""
            CREATE TABLE IF NOT EXISTS rejected_host_versions (
                host_id TEXT NOT NULL,
                wire_modified_at REAL NOT NULL,
                received_at REAL NOT NULL,
                PRIMARY KEY (host_id, wire_modified_at)
            );
            """)
        } catch {
            // Never cache a half-initialized connection: openIfNeeded no-ops once
            // connection.db is set, which would make withSQLiteRetry retry against
            // a schema-less handle forever instead of reopening.
            finalizeCachedStatements()
            sqlite3_close(handle)
            connection.db = nil
            throw error
        }
    }

    private func shouldPrune(at timestamp: Date) -> Bool {
        guard let lastPruneAttempt else { return true }
        return timestamp.timeIntervalSince(lastPruneAttempt) >= pruneInterval
    }

    private func isTransientSQLiteError(_ error: Error) -> Bool {
        guard let sqliteError = error as? SQLiteHistoryError else { return false }
        return sqliteError.isTransient
    }

    private func insert(
        _ results: [PingResult],
        synced: Bool,
        replacingExisting: Bool
    ) throws {
        try withImmediateTransaction {
            // A local deletion may race the receiver's earlier lookup. Check
            // pending tombstones in the same transaction as the remote insert.
            let pending = synced ? try pendingSampleDeletionsSync(matching: results.map(\.id)) : []
            _ = try insertRows(results.filter { !pending.contains($0.id) }, synced: synced, replacingExisting: replacingExisting)
        }
    }

    private func insertRows(
        _ results: [PingResult],
        synced: Bool,
        replacingExisting: Bool
    ) throws -> Date? {
        let insertVerb = replacingExisting ? "INSERT OR REPLACE" : "INSERT OR IGNORE"
        let sql = """
        \(insertVerb) INTO ping_samples
        (id, host_id, address, method, port, timestamp, latency_ms, failure_reason, metadata_note, metadata_json,
         latitude, longitude, horizontal_accuracy, network_name, network_interface,
         network_interface_top, network_name_top, is_vpn, synced)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
        """
        return try withStatement(sql) { statement in
            var newestInsertedTimestamp: Date?
            for result in results {
                try bindInsert(result, to: statement)
                sqlite3_bind_int(statement, 19, synced ? 1 : 0)
                let stepResult = sqlite3_step(statement)
                guard stepResult == SQLITE_DONE else {
                    throw sqliteError(.stepFailed, code: stepResult)
                }
                if sqlite3_changes(connection.db) > 0,
                   newestInsertedTimestamp.map({ result.timestamp > $0 }) ?? true {
                    newestInsertedTimestamp = result.timestamp
                }
                sqlite3_reset(statement)
                sqlite3_clear_bindings(statement)
            }
            return newestInsertedTimestamp
        }
    }
    private func bindInsert(_ result: PingResult, to statement: OpaquePointer) throws {
        bindText(result.id.uuidString, to: 1, in: statement)
        bindText(result.hostID.uuidString, to: 2, in: statement)
        bindText(result.address, to: 3, in: statement)
        bindText(result.methodRawValue, to: 4, in: statement)
        if let port = result.port {
            sqlite3_bind_int64(statement, 5, Int64(port))
        } else {
            sqlite3_bind_null(statement, 5)
        }
        sqlite3_bind_double(statement, 6, result.timestamp.timeIntervalSince1970)
        if let latency = result.latency {
            sqlite3_bind_double(statement, 7, latency.milliseconds)
        } else {
            sqlite3_bind_null(statement, 7)
        }
        if let failureReason = result.failureReasonRawValue {
            // Local SQLite is not a wire format: keep the concrete case (or a
            // newer peer's raw unknown string) so reloads/exports/re-upload
            // retain it; older builds degrade unknown strings without crashing.
            bindText(failureReason, to: 8, in: statement)
        } else {
            sqlite3_bind_null(statement, 8)
        }
        if let note = result.metadata.note {
            bindText(note, to: 9, in: statement)
        } else {
            sqlite3_bind_null(statement, 9)
        }
        if result.metadata.starlink != nil,
           let metadataData = try? metadataEncoder.encode(result.metadata),
           let metadataText = String(data: metadataData, encoding: .utf8) {
            bindText(metadataText, to: 10, in: statement)
        } else {
            sqlite3_bind_null(statement, 10)
        }
        if let location = result.location {
            sqlite3_bind_double(statement, 11, location.latitude)
            sqlite3_bind_double(statement, 12, location.longitude)
            if let horizontalAccuracy = location.horizontalAccuracy {
                sqlite3_bind_double(statement, 13, horizontalAccuracy)
            } else {
                sqlite3_bind_null(statement, 13)
            }
            if let networkName = location.networkName {
                bindText(networkName, to: 14, in: statement)
            } else {
                sqlite3_bind_null(statement, 14)
            }
            if let networkInterface = location.networkInterface {
                bindText(networkInterface, to: 15, in: statement)
            } else {
                sqlite3_bind_null(statement, 15)
            }
        } else {
            for index in 11...15 {
                sqlite3_bind_null(statement, Int32(index))
            }
        }
        if let networkInterface = result.networkInterface {
            bindText(networkInterface, to: 16, in: statement)
        } else {
            sqlite3_bind_null(statement, 16)
        }
        if let networkName = result.networkName {
            bindText(networkName, to: 17, in: statement)
        } else {
            sqlite3_bind_null(statement, 17)
        }
        sqlite3_bind_int(statement, 18, result.isVPN ? 1 : 0)
    }

    private func query(hostID: UUID, since: Date, limit: Int) throws -> [PingResult] {
        let sql = """
        SELECT id, host_id, address, method, port, timestamp, latency_ms, failure_reason, metadata_note, metadata_json,
               latitude, longitude, horizontal_accuracy, network_name, network_interface,
               network_interface_top, network_name_top, is_vpn
        FROM ping_samples
        WHERE host_id = ? AND timestamp >= ?
        ORDER BY timestamp ASC
        LIMIT ?;
        """
        var results: [PingResult] = []
        try withStatement(sql) { statement in
            bindText(hostID.uuidString, to: 1, in: statement)
            sqlite3_bind_double(statement, 2, since.timeIntervalSince1970)
            sqlite3_bind_int64(statement, 3, Int64(limit))

            var stepResult = sqlite3_step(statement)
            while stepResult == SQLITE_ROW {
                if let result = result(from: statement) {
                    results.append(result)
                }
                stepResult = sqlite3_step(statement)
            }
            guard stepResult == SQLITE_DONE else {
                throw sqliteError(.stepFailed, code: stepResult)
            }
        }
        return results
    }

    private func queryLatest(hostID: UUID, since: Date, limit: Int) throws -> [PingResult] {
        let sql = """
        SELECT id, host_id, address, method, port, timestamp, latency_ms, failure_reason, metadata_note, metadata_json,
               latitude, longitude, horizontal_accuracy, network_name, network_interface,
               network_interface_top, network_name_top, is_vpn
        FROM ping_samples
        WHERE host_id = ? AND timestamp >= ?
        ORDER BY timestamp DESC
        LIMIT ?;
        """
        var results: [PingResult] = []
        try withStatement(sql) { statement in
            bindText(hostID.uuidString, to: 1, in: statement)
            sqlite3_bind_double(statement, 2, since.timeIntervalSince1970)
            sqlite3_bind_int64(statement, 3, Int64(limit))

            var stepResult = sqlite3_step(statement)
            while stepResult == SQLITE_ROW {
                if let result = result(from: statement) {
                    results.append(result)
                }
                stepResult = sqlite3_step(statement)
            }
            guard stepResult == SQLITE_DONE else {
                throw sqliteError(.stepFailed, code: stepResult)
            }
        }
        return results
    }

    private func queryLatest(
        hostIDs: [UUID],
        since: Date,
        limitPerHost: Int
    ) throws -> [UUID: [PingResult]] {
        guard let db = connection.db else {
            throw SQLiteHistoryError.openFailed(message: "database is not open")
        }
        let variableLimit = max(3, Int(sqlite3_limit(db, SQLITE_LIMIT_VARIABLE_NUMBER, -1)))
        let maximumHostsPerQuery = max(1, variableLimit - 2)
        var results: [UUID: [PingResult]] = [:]
        for hostID in hostIDs { results[hostID] = [] }
        for startIndex in stride(from: 0, to: hostIDs.count, by: maximumHostsPerQuery) {
            let endIndex = min(hostIDs.count, startIndex + maximumHostsPerQuery)
            let chunk = Array(hostIDs[startIndex..<endIndex])
            let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ", ")
            let sql = """
            WITH ranked AS (
                SELECT id, host_id, address, method, port, timestamp, latency_ms, failure_reason,
                       metadata_note, metadata_json, latitude, longitude, horizontal_accuracy,
                       network_name, network_interface, network_interface_top, network_name_top,
                       is_vpn,
                       ROW_NUMBER() OVER (PARTITION BY host_id ORDER BY timestamp DESC, id DESC) AS row_number
                FROM ping_samples
                WHERE host_id IN (\(placeholders)) AND timestamp >= ?
            )
            SELECT id, host_id, address, method, port, timestamp, latency_ms, failure_reason,
                   metadata_note, metadata_json, latitude, longitude, horizontal_accuracy,
                   network_name, network_interface, network_interface_top, network_name_top, is_vpn
            FROM ranked
            WHERE row_number <= ?
            ORDER BY host_id ASC, timestamp DESC, id DESC;
            """
            try withStatement(sql) { statement in
                for (offset, hostID) in chunk.enumerated() {
                    bindText(hostID.uuidString, to: Int32(offset + 1), in: statement)
                }
                sqlite3_bind_double(statement, Int32(chunk.count + 1), since.timeIntervalSince1970)
                sqlite3_bind_int64(statement, Int32(chunk.count + 2), Int64(limitPerHost))
                var stepResult = sqlite3_step(statement)
                while stepResult == SQLITE_ROW {
                    if let result = result(from: statement) {
                        results[result.hostID, default: []].append(result)
                    }
                    stepResult = sqlite3_step(statement)
                }
                guard stepResult == SQLITE_DONE else {
                    throw sqliteError(.stepFailed, code: stepResult)
                }
            }
        }
        return results
    }

    private func queryWeeklyDigestSamples(
        hostIDs: [UUID],
        since: Date,
        through: Date
    ) throws -> [HistoryWeeklyDigestSample] {
        var samples: [HistoryWeeklyDigestSample] = []
        try streamWeeklyDigestSamples(
            hostIDs: hostIDs,
            since: since,
            through: through
        ) {
            samples.append($0)
        }
        return samples
    }

    private func streamWeeklyDigestSamples(
        hostIDs: [UUID],
        since: Date,
        through: Date,
        onSample: (HistoryWeeklyDigestSample) -> Void
    ) throws {
        guard let db = connection.db else {
            throw SQLiteHistoryError.openFailed(message: "database is not open")
        }
        let variableLimit = Int(sqlite3_limit(db, SQLITE_LIMIT_VARIABLE_NUMBER, -1))
        let maximumHostsPerQuery = max(1, variableLimit - 2)
        for startIndex in stride(from: 0, to: hostIDs.count, by: maximumHostsPerQuery) {
            let endIndex = min(hostIDs.count, startIndex + maximumHostsPerQuery)
            try streamWeeklyDigestSampleChunk(
                hostIDs: Array(hostIDs[startIndex..<endIndex]),
                since: since,
                through: through,
                onSample: onSample
            )
        }
    }

    private func executeIDBatches(
        ids: [UUID],
        statement: (String) -> String
    ) throws {
        guard let db = connection.db else {
            throw SQLiteHistoryError.openFailed(message: "database is not open")
        }
        let variableLimit = max(1, Int(sqlite3_limit(db, SQLITE_LIMIT_VARIABLE_NUMBER, -1)))
        for startIndex in stride(from: 0, to: ids.count, by: variableLimit) {
            let endIndex = min(ids.count, startIndex + variableLimit)
            let chunk = ids[startIndex..<endIndex]
            let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ", ")
            try withStatement(statement(placeholders)) { prepared in
                for (offset, id) in chunk.enumerated() {
                    bindText(id.uuidString, to: Int32(offset + 1), in: prepared)
                }
                let result = sqlite3_step(prepared)
                guard result == SQLITE_DONE else {
                    throw sqliteError(.stepFailed, code: result)
                }
            }
        }
    }

    private func streamWeeklyDigestSampleChunk(
        hostIDs: [UUID],
        since: Date,
        through: Date,
        onSample: (HistoryWeeklyDigestSample) -> Void
    ) throws {
        let placeholders = Array(repeating: "?", count: hostIDs.count).joined(separator: ", ")
        let sql = """
        SELECT id, host_id, timestamp, latency_ms, failure_reason,
               CASE WHEN json_valid(metadata_json)
                    THEN json_extract(metadata_json, '$.starlink.popPingDropRate')
               END,
               COALESCE(network_interface_top, network_interface),
               COALESCE(network_name_top, network_name)
        FROM ping_samples
        WHERE host_id IN (\(placeholders)) AND timestamp >= ? AND timestamp <= ?
        ORDER BY host_id ASC, timestamp ASC, id ASC;
        """
        try withStatement(sql) { statement in
            for (offset, hostID) in hostIDs.enumerated() {
                bindText(hostID.uuidString, to: Int32(offset + 1), in: statement)
            }
            let sinceIndex = Int32(hostIDs.count + 1)
            sqlite3_bind_double(statement, sinceIndex, since.timeIntervalSince1970)
            sqlite3_bind_double(statement, sinceIndex + 1, through.timeIntervalSince1970)

            var stepResult = sqlite3_step(statement)
            while stepResult == SQLITE_ROW {
                if let sample = weeklyDigestSample(from: statement) {
                    onSample(sample)
                }
                stepResult = sqlite3_step(statement)
            }
            guard stepResult == SQLITE_DONE else {
                throw sqliteError(.stepFailed, code: stepResult)
            }
        }
    }

    private func queryUnsynced(limit: Int, after cursor: PingHistoryOutboxCursor?) throws -> [PingResult] {
        let cursorCondition = cursor == nil ? "" : " AND (timestamp, id) < (?, ?)"
        let sql = """
        SELECT id, host_id, address, method, port, timestamp, latency_ms, failure_reason, metadata_note, metadata_json,
               latitude, longitude, horizontal_accuracy, network_name, network_interface,
               network_interface_top, network_name_top, is_vpn
        FROM ping_samples
        WHERE synced = 0\(cursorCondition)
        ORDER BY timestamp DESC, id DESC
        LIMIT ?;
        """
        var results: [PingResult] = []
        try withStatement(sql) { statement in
            if let cursor {
                sqlite3_bind_double(statement, 1, cursor.timestamp.timeIntervalSince1970)
                bindText(cursor.id.uuidString, to: 2, in: statement)
                sqlite3_bind_int64(statement, 3, Int64(limit))
            } else {
                sqlite3_bind_int64(statement, 1, Int64(limit))
            }
            var stepResult = sqlite3_step(statement)
            while stepResult == SQLITE_ROW {
                if let result = result(from: statement) { results.append(result) }
                stepResult = sqlite3_step(statement)
            }
            guard stepResult == SQLITE_DONE else { throw sqliteError(.stepFailed, code: stepResult) }
        }
        return results
    }

    private func streamSamples(hostID: UUID, since: Date, to writer: HistoryExportSampleWriter) throws -> Int {
        let sql = """
        SELECT id, host_id, address, method, port, timestamp, latency_ms, failure_reason, metadata_note, metadata_json,
               latitude, longitude, horizontal_accuracy, network_name, network_interface,
               network_interface_top, network_name_top, is_vpn
        FROM ping_samples
        WHERE host_id = ? AND timestamp >= ?
        ORDER BY timestamp ASC;
        """
        var count = 0
        try withStatement(sql) { statement in
            bindText(hostID.uuidString, to: 1, in: statement)
            sqlite3_bind_double(statement, 2, since.timeIntervalSince1970)

            var stepResult = sqlite3_step(statement)
            while stepResult == SQLITE_ROW {
                if let result = result(from: statement) {
                    try writer.write(result)
                    count += 1
                }
                stepResult = sqlite3_step(statement)
            }
            guard stepResult == SQLITE_DONE else {
                throw sqliteError(.stepFailed, code: stepResult)
            }
        }
        return count
    }

    private struct PruneResult {
        let ids: [UUID]
        let deletedCount: Int
    }

    private func pruneSync(
        olderThan cutoff: Date,
        excludingIDs: [UUID] = [],
        collectIDsForHandler: Bool = true
    ) throws -> PruneResult {
        // Collect IDs about to be deleted when a retention-prune handler is
        // installed for append callbacks or durable mirroring. Explicit
        // pruning discards callback IDs, so it can skip that scan when sync
        // is off. Mirroring stays inside the surrounding delete transaction.
        var prunedIDs: [UUID] = []
        let shouldMirror = retentionPruneHandler != nil && shouldMirrorRetentionDeletions()
        if retentionPruneHandler != nil, collectIDsForHandler || shouldMirror {
            prunedIDs = try prunedSampleIDs(olderThan: cutoff, excludingIDs: excludingIDs)
            if shouldMirror {
                try markPendingSampleDeletionsSync(prunedIDs)
            }
        }
        guard !excludingIDs.isEmpty else {
            let deleted = try withStatement("DELETE FROM ping_samples WHERE timestamp < ?;") { statement -> Int in
                sqlite3_bind_double(statement, 1, cutoff.timeIntervalSince1970)
                let result = sqlite3_step(statement)
                guard result == SQLITE_DONE else {
                    throw sqliteError(.stepFailed, code: result)
                }
                return Int(sqlite3_changes(connection.db))
            }
            return PruneResult(ids: prunedIDs, deletedCount: deleted)
        }
        let encodedIDs = try metadataEncoder.encode(excludingIDs.map(\.uuidString))
        guard let jsonIDs = String(data: encodedIDs, encoding: .utf8) else {
            throw SQLiteHistoryError.stepFailed(code: SQLITE_MISMATCH, message: "unable to encode retention exclusions")
        }
        let sql = """
        DELETE FROM ping_samples
        WHERE timestamp < ?
          AND id NOT IN (SELECT value FROM json_each(?));
        """
        let deleted = try withStatement(sql) { statement -> Int in
            sqlite3_bind_double(statement, 1, cutoff.timeIntervalSince1970)
            bindText(jsonIDs, to: 2, in: statement)
            let result = sqlite3_step(statement)
            guard result == SQLITE_DONE else {
                throw sqliteError(.stepFailed, code: result)
            }
            return Int(sqlite3_changes(connection.db))
        }
        return PruneResult(ids: prunedIDs, deletedCount: deleted)
    }

    private func prunedSampleIDs(olderThan cutoff: Date, excludingIDs: [UUID]) throws -> [UUID] {
        var ids: [UUID] = []
        func collect(_ sql: String, bindExclusions: (OpaquePointer) throws -> Void) throws {
            try withStatement(sql) { statement in
                sqlite3_bind_double(statement, 1, cutoff.timeIntervalSince1970)
                try bindExclusions(statement)
                while true {
                    let result = sqlite3_step(statement)
                    if result == SQLITE_DONE { break }
                    guard result == SQLITE_ROW else {
                        throw sqliteError(.stepFailed, code: result)
                    }
                    if let text = text(at: 0, in: statement), let id = UUID(uuidString: text) {
                        ids.append(id)
                    }
                }
            }
        }
        if excludingIDs.isEmpty {
            try collect("SELECT id FROM ping_samples WHERE timestamp < ?;") { _ in }
        } else {
            let encodedIDs = try metadataEncoder.encode(excludingIDs.map(\.uuidString))
            guard let jsonIDs = String(data: encodedIDs, encoding: .utf8) else {
                throw SQLiteHistoryError.stepFailed(code: SQLITE_MISMATCH, message: "unable to encode retention exclusions")
            }
            try collect(
                "SELECT id FROM ping_samples WHERE timestamp < ? AND id NOT IN (SELECT value FROM json_each(?));"
            ) { statement in
                bindText(jsonIDs, to: 2, in: statement)
            }
        }
        return ids
    }

    private func weeklyDigestSample(from statement: OpaquePointer) -> HistoryWeeklyDigestSample? {
        guard let idText = text(at: 0, in: statement),
              let id = UUID(uuidString: idText),
              let hostIDText = text(at: 1, in: statement),
              let hostID = UUID(uuidString: hostIDText) else {
            return nil
        }
        let latencyMilliseconds: Double?
        if sqlite3_column_type(statement, 3) == SQLITE_NULL {
            latencyMilliseconds = nil
        } else {
            let value = sqlite3_column_double(statement, 3)
            latencyMilliseconds = value.isFinite && value >= 0 && value <= Self.maxStoredLatencyMilliseconds
                ? value
                : nil
        }
        // Only accept a finite numeric JSON value. Non-finite Starlink rates
        // are stored as text ("NaN"/"+Infinity"); sqlite3_column_double on
        // TEXT would silently turn them into 0.0 (zero loss) instead of nil.
        let lossColumnType = sqlite3_column_type(statement, 5)
        let lossFractionOverride: Double?
        if lossColumnType == SQLITE_FLOAT || lossColumnType == SQLITE_INTEGER {
            let value = sqlite3_column_double(statement, 5)
            lossFractionOverride = value.isFinite ? value : nil
        } else {
            lossFractionOverride = nil
        }
        return HistoryWeeklyDigestSample(
            id: id,
            hostID: hostID,
            timestamp: Date(timeIntervalSince1970: sqlite3_column_double(statement, 2)),
            latencyMilliseconds: latencyMilliseconds,
            failureReason: text(at: 4, in: statement).map { FailureReason(rawValue: $0) ?? .unknown },
            lossFractionOverride: lossFractionOverride,
            networkInterface: text(at: 6, in: statement),
            networkName: text(at: 7, in: statement)
        )
    }

    private func execute(_ sql: String) throws {
        guard let db = connection.db else { throw SQLiteHistoryError.openFailed(message: "database is not open") }
        var errorMessage: UnsafeMutablePointer<CChar>?
        let result = sqlite3_exec(db, sql, nil, nil, &errorMessage)
        guard result == SQLITE_OK else {
            let message = errorMessage.map { String(cString: $0) } ?? Self.errorMessage(db)
            if let errorMessage {
                sqlite3_free(errorMessage)
            }
            throw SQLiteHistoryError.stepFailed(code: result, message: message)
        }
    }

    private func withImmediateTransaction(_ body: () throws -> Void) throws {
        try execute("BEGIN IMMEDIATE;")
        transactionObserver?(.beginImmediate)
        do {
            try body()
            try execute("COMMIT;")
            transactionObserver?(.commit)
        } catch {
            try? execute("ROLLBACK;")
            transactionObserver?(.rollback)
            throw error
        }
    }

    private func addColumnIfNeeded(table: String, column: String, definition: String) throws {
        guard connection.db != nil else { throw SQLiteHistoryError.openFailed(message: "database is not open") }
        guard try !columnExists(table: table, column: column) else { return }
        columnMigrationHookForTesting?(table, column)
        do {
            try execute("ALTER TABLE \(table) ADD COLUMN \(column) \(definition);")
        } catch {
            // Two processes opening a pre-migration DB concurrently can both
            // observe the missing column; the loser's ALTER fails. Confirm the
            // column now exists instead of matching SQLite's English error
            // wording, and only then treat it as success.
            if try !columnExists(table: table, column: column) {
                throw error
            }
        }
    }

    private func columnExists(table: String, column: String) throws -> Bool {
        let escapedTable = table.replacingOccurrences(of: "'", with: "''")
        var exists = false
        try withStatement("PRAGMA table_info('\(escapedTable)');") { statement in
            while sqlite3_step(statement) == SQLITE_ROW {
                if text(at: 1, in: statement) == column {
                    exists = true
                    break
                }
            }
        }
        return exists
    }

    private func withStatement<Value>(
        _ sql: String,
        _ body: (OpaquePointer) throws -> Value
    ) throws -> Value {
        let statement = try cachedStatement(sql)
        defer {
            sqlite3_reset(statement)
            sqlite3_clear_bindings(statement)
        }
        return try body(statement)
    }

    private func cachedStatement(_ sql: String) throws -> OpaquePointer {
        if let statement = statementCache[sql] {
            return statement
        }
        guard let db = connection.db else { throw SQLiteHistoryError.openFailed(message: "database is not open") }
        var statement: OpaquePointer?
        let result = sqlite3_prepare_v2(db, sql, -1, &statement, nil)
        guard result == SQLITE_OK,
              let statement else {
            throw SQLiteHistoryError.prepareFailed(code: result, message: Self.errorMessage(db))
        }
        statementCache[sql] = statement
        return statement
    }

    private func finalizeCachedStatements() {
        for statement in statementCache.values {
            sqlite3_finalize(statement)
        }
        statementCache.removeAll()
    }

    private func sqliteError(_ fallback: SQLiteHistoryError.Kind, code: Int32) -> SQLiteHistoryError {
        guard let db = connection.db else {
            return .openFailed(message: "database is not open")
        }
        switch fallback {
        case .prepareFailed:
            return .prepareFailed(code: code, message: Self.errorMessage(db))
        case .stepFailed:
            return .stepFailed(code: code, message: Self.errorMessage(db))
        }
    }

    private static func errorMessage(_ db: OpaquePointer) -> String {
        guard let message = sqlite3_errmsg(db) else { return "unknown SQLite error" }
        return String(cString: message)
    }

    private func result(from statement: OpaquePointer) -> PingResult? {
        guard let idText = text(at: 0, in: statement),
              let id = UUID(uuidString: idText),
              let hostIDText = text(at: 1, in: statement),
              let hostID = UUID(uuidString: hostIDText),
              let address = text(at: 2, in: statement),
              let methodText = text(at: 3, in: statement) else {
            return nil
        }
        let method = PingMethod(rawValue: methodText) ?? .tcp

        let port: UInt16?
        if sqlite3_column_type(statement, 4) == SQLITE_NULL {
            port = nil
        } else {
            port = UInt16(clamping: sqlite3_column_int64(statement, 4))
        }

        let timestamp = Date(timeIntervalSince1970: sqlite3_column_double(statement, 5))
        let latency: Duration?
        if sqlite3_column_type(statement, 6) == SQLITE_NULL {
            latency = nil
        } else {
            // A corrupt or externally edited row (NaN/Infinity/huge REAL) would trap
            // converting to Duration's Int128 attoseconds — and re-trap on every read.
            let latencyMilliseconds = sqlite3_column_double(statement, 6)
            if latencyMilliseconds.isFinite, latencyMilliseconds >= 0,
               latencyMilliseconds <= Self.maxStoredLatencyMilliseconds {
                latency = .milliseconds(latencyMilliseconds)
            } else {
                latency = nil
            }
        }
        let failureReasonText = text(at: 7, in: statement)
        let failureReason = failureReasonText.map { FailureReason(rawValue: $0) ?? .unknown }
        let metadata: ProbeMetadata
        if let metadataText = text(at: 9, in: statement),
           let metadataData = metadataText.data(using: .utf8),
           let decoded = try? metadataDecoder.decode(ProbeMetadata.self, from: metadataData) {
            metadata = decoded
        } else {
            metadata = ProbeMetadata(note: text(at: 8, in: statement))
        }
        let location: SampleLocation?
        if sqlite3_column_type(statement, 10) != SQLITE_NULL,
           sqlite3_column_type(statement, 11) != SQLITE_NULL {
            let horizontalAccuracy = sqlite3_column_type(statement, 12) == SQLITE_NULL
                ? nil
                : sqlite3_column_double(statement, 12)
            location = SampleLocation(
                latitude: sqlite3_column_double(statement, 10),
                longitude: sqlite3_column_double(statement, 11),
                horizontalAccuracy: horizontalAccuracy,
                networkName: text(at: 13, in: statement),
                networkInterface: text(at: 14, in: statement)
            )
        } else {
            location = nil
        }

        return PingResult(
            id: id,
            hostID: hostID,
            address: address,
            method: method,
            port: port,
            timestamp: timestamp,
            latency: latency,
            failureReason: failureReason,
            metadata: metadata,
            location: location,
            networkInterface: text(at: 15, in: statement),
            networkName: text(at: 16, in: statement),
            isVPN: sqlite3_column_type(statement, 17) != SQLITE_NULL
                && sqlite3_column_int(statement, 17) != 0,
            preservedForeignMethodRawValue: methodText,
            preservedForeignFailureReasonRawValue: failureReasonText
        )
    }

    private func bindText(_ value: String, to index: Int32, in statement: OpaquePointer) {
        // Explicit UTF-8 byte length preserves embedded NULs (raw foreign
        // method/failure-reason values can contain them).
        value.withCString { cString in
            _ = sqlite3_bind_text(statement, index, cString, Int32(value.utf8.count), sqliteTransient)
        }
    }

    private func text(at index: Int32, in statement: OpaquePointer) -> String? {
        guard let pointer = sqlite3_column_text(statement, index) else { return nil }
        let byteCount = Int(sqlite3_column_bytes(statement, index))
        guard byteCount > 0 else { return "" }
        let data = Data(bytes: pointer, count: byteCount)
        return String(data: data, encoding: .utf8)
    }
}

private enum SQLiteHistoryError: Error, CustomStringConvertible {
    enum Kind {
        case prepareFailed
        case stepFailed
    }

    case openFailed(message: String)
    case prepareFailed(code: Int32, message: String)
    case stepFailed(code: Int32, message: String)

    var description: String {
        switch self {
        case .openFailed(let message):
            "SQLite open failed: \(message)"
        case .prepareFailed(let code, let message):
            "SQLite prepare failed (\(code)): \(message)"
        case .stepFailed(let code, let message):
            "SQLite step failed (\(code)): \(message)"
        }
    }

    var isTransient: Bool {
        switch self {
        case .openFailed:
            return false
        case .prepareFailed(let code, _), .stepFailed(let code, _):
            // Extended result codes (SQLITE_BUSY_SNAPSHOT=517 etc.) share the
            // primary code in the low byte.
            let primaryCode = code & 0xFF
            return primaryCode == SQLITE_BUSY || primaryCode == SQLITE_LOCKED
        }
    }
}

private final class SQLiteConnection: @unchecked Sendable {
    var db: OpaquePointer?

    deinit {
        if let db {
            sqlite3_close(db)
        }
    }
}

private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

public extension Duration {
    static func days(_ value: Double) -> Duration {
        .seconds(value * 86_400)
    }
}
