import Foundation

public struct SharedHostStoreState: Equatable, Sendable {
    public var hosts: [HostConfig]
    public var primaryHostID: UUID?
    public var selectedHostID: UUID?

    public init(
        hosts: [HostConfig],
        primaryHostID: UUID? = nil,
        selectedHostID: UUID? = nil
    ) {
        self.hosts = hosts
        self.primaryHostID = primaryHostID
        self.selectedHostID = selectedHostID
    }

    /// Shared sanitization rule: drop/sanitize invalid or duplicate hosts and
    /// clear primary/selected IDs that no longer point at a retained host.
    public func sanitized() -> SharedHostStoreState {
        let hosts = HostConfig.sanitizedHosts(hosts)
        let ids = Set(hosts.map(\.id))
        return SharedHostStoreState(
            hosts: hosts,
            primaryHostID: primaryHostID.flatMap { ids.contains($0) ? $0 : nil },
            selectedHostID: selectedHostID.flatMap { ids.contains($0) ? $0 : nil }
        )
    }
}

public enum SharedHostStoreReconciliation {
    /// Applies only the host-list changes made by the local app since its last
    /// observed state onto the newest shared state. CloudKit writes can land in
    /// the shared store while an accepted-state callback is queued; treating a
    /// stale app snapshot as a whole-state replacement would erase those writes.
    /// Host records remain whole-value last-writer-wins: a later local edit to
    /// the same host replaces the accepted remote host exactly.
    public static func mergingLocalChanges(
        from baseline: SharedHostStoreState,
        desired local: SharedHostStoreState,
        into latest: SharedHostStoreState
    ) -> SharedHostStoreState {
        let baselineHosts = HostConfig.sanitizedHosts(baseline.hosts)
        let localHosts = HostConfig.sanitizedHosts(local.hosts)
        let latestHosts = HostConfig.sanitizedHosts(latest.hosts)
        let baselineByID = Dictionary(uniqueKeysWithValues: baselineHosts.map { ($0.id, $0) })
        let localByID = Dictionary(uniqueKeysWithValues: localHosts.map { ($0.id, $0) })
        var mergedByID = Dictionary(uniqueKeysWithValues: latestHosts.map { ($0.id, $0) })
        var mergedOrder = latestHosts.map(\.id)

        let deletedIDs = Set(baselineByID.keys).subtracting(localByID.keys)
        for id in deletedIDs {
            mergedByID[id] = nil
        }
        mergedOrder.removeAll { deletedIDs.contains($0) }

        for host in localHosts where baselineByID[host.id] != host {
            if mergedByID.updateValue(host, forKey: host.id) == nil {
                mergedOrder.append(host.id)
            }
        }

        let baselineOrder = baselineHosts.map(\.id)
        let localOrder = localHosts.map(\.id)
        if baselineOrder != localOrder {
            let localIDs = Set(localOrder)
            let remotelyAddedIDs = mergedOrder.filter { !localIDs.contains($0) && mergedByID[$0] != nil }
            mergedOrder = localOrder.filter { mergedByID[$0] != nil } + remotelyAddedIDs
        }

        let finalIDs = Array(mergedOrder.filter { mergedByID[$0] != nil }.prefix(64))
        let finalIDSet = Set(finalIDs)
        let hosts = finalIDs.compactMap { mergedByID[$0] }
        let primaryCandidate = baseline.primaryHostID != local.primaryHostID
            ? local.primaryHostID
            : latest.primaryHostID
        let selectedCandidate = baseline.selectedHostID != local.selectedHostID
            ? local.selectedHostID
            : latest.selectedHostID
        return SharedHostStoreState(
            hosts: hosts,
            primaryHostID: primaryCandidate.flatMap { finalIDSet.contains($0) ? $0 : nil },
            selectedHostID: selectedCandidate.flatMap { finalIDSet.contains($0) ? $0 : nil }
        )
    }
}

public enum SharedHostStoreCodecError: Error, Equatable {
    case unsupportedSchemaVersion(Int)
}

public enum SharedHostStoreCodec {
    public static let currentSchemaVersion = 1

    public static func encode(_ state: SharedHostStoreState) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.nonConformingFloatEncodingStrategy = .convertToString(
            positiveInfinity: "+Infinity",
            negativeInfinity: "-Infinity",
            nan: "NaN"
        )
        return try encoder.encode(Envelope(state: state))
    }

    public static func decode(_ data: Data) throws -> SharedHostStoreState {
        let decoder = JSONDecoder()
        decoder.nonConformingFloatDecodingStrategy = .convertFromString(
            positiveInfinity: "+Infinity",
            negativeInfinity: "-Infinity",
            nan: "NaN"
        )
        return try decoder.decode(Envelope.self, from: data).state
    }
}

public enum SharedHostStoreKeys {
    public static let current = "PingScope.shared.hostStore"
    public static let macHosts = "hostConfigs"
    public static let macPrimaryHostID = "primaryHostID"
    public static let iOSHosts = "PingScope.iOS.hosts"
    public static let iOSSelectedHostID = "PingScope.iOS.selectedHostID"
}

public enum SharedHostStoreLegacyPlatform: Sendable {
    case macOS
    case iOS
}

public enum SharedHostStoreLoadSource: Equatable, Sendable {
    case shared
    case legacy
    case missing
    case unreadable
}

public struct SharedHostStoreLoadResult: Equatable, Sendable {
    public let state: SharedHostStoreState?
    public let source: SharedHostStoreLoadSource

    public init(state: SharedHostStoreState?, source: SharedHostStoreLoadSource) {
        self.state = state
        self.source = source
    }
}

public protocol SharedHostStoring: Sendable {
    func load() -> SharedHostStoreLoadResult
    func save(_ state: SharedHostStoreState) throws
    /// Monotonic store write revision used to distinguish an untouched host
    /// list from an edit that changed values and reverted to the same state.
    func revision() -> UInt64
    func hostRevision(_ id: UUID) -> UInt64
    func save(_ state: SharedHostStoreState, ifHostListMatches expectedHosts: [HostConfig]) throws -> Bool
    func save(
        _ state: SharedHostStoreState,
        ifHostListMatches expectedHosts: [HostConfig],
        matchingRevision expectedRevision: UInt64
    ) throws -> Bool
}

public extension SharedHostStoring {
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

/// UserDefaults persistence shared by both applications.
///
/// A current envelope is preferred. Malformed envelopes and schema versions newer
/// than this build are never overwritten during load; the store falls back to the
/// platform's legacy data when available. Saving writes the shared envelope first,
/// then mirrors the legacy representation so a downgraded app retains the latest
/// successfully saved host configuration.
public final class UserDefaultsSharedHostStore: SharedHostStoring, @unchecked Sendable {
    /// Cloud reception and app persistence construct separate store instances
    /// over the same defaults domain. One process-wide coordinator makes the
    /// compare/merge/save step indivisible across every such instance.
    private static let atomicCoordinator = SharedHostStoreAtomicCoordinator()

    private let defaults: UserDefaults
    private let legacyPlatform: SharedHostStoreLegacyPlatform
    private var lastObservedState: SharedHostStoreState?

    public init(defaults: UserDefaults = .standard, legacyPlatform: SharedHostStoreLegacyPlatform) {
        self.defaults = defaults
        self.legacyPlatform = legacyPlatform
    }

    private static let revisionDefaultsKey = "PingScope.SharedHostStore.Revision"

    private static let hostRevisionsDefaultsKey = "PingScope.SharedHostStore.HostRevisions"

    public func revision() -> UInt64 {
        Self.atomicCoordinator.withLock {
            UInt64(max(0, defaults.integer(forKey: Self.revisionDefaultsKey)))
        }
    }

    public func hostRevision(_ id: UUID) -> UInt64 {
        Self.atomicCoordinator.withLock {
            let raw = defaults.dictionary(forKey: Self.hostRevisionsDefaultsKey) ?? [:]
            let value = (raw[id.uuidString] as? NSNumber)?.intValue ?? (raw[id.uuidString] as? Int) ?? 0
            return UInt64(max(0, value))
        }
    }

    public func load() -> SharedHostStoreLoadResult {
        Self.atomicCoordinator.withLock {
            let result = loadUnlocked()
            lastObservedState = result.state
            return result
        }
    }

    public func save(_ desiredState: SharedHostStoreState) throws {
        try Self.atomicCoordinator.withLock {
            try saveUnlocked(desiredState, latest: loadUnlocked())
        }
    }

    /// Conditionally saves against the same observation used to authorize a
    /// recovery. Other in-process store writers cannot interleave the check
    /// and write; an ordinary save retains its existing merge behavior.
    public func save(
        _ desiredState: SharedHostStoreState,
        ifUnchangedSince observation: SharedHostStoreLoadResult
    ) throws -> Bool {
        try Self.atomicCoordinator.withLock {
            let latest = loadUnlocked()
            guard Self.matchesRecoveryObservation(latest, observation) else { return false }
            try saveUnlocked(desiredState, latest: latest)
            return true
        }
    }

    private static func matchesRecoveryObservation(
        _ latest: SharedHostStoreLoadResult,
        _ observation: SharedHostStoreLoadResult
    ) -> Bool {
        if latest == observation { return true }
        // Decoding deliberately retains nonfinite thresholds, whose NaN
        // values are not reflexively equal. Compare their persisted form
        // without sanitizing away an actual intervening configuration edit.
        guard latest.source == observation.source,
              let latestState = latest.state,
              let observedState = observation.state,
              let latestData = try? SharedHostStoreCodec.encode(latestState),
              let observedData = try? SharedHostStoreCodec.encode(observedState) else { return false }
        return latestData == observedData
    }

    private func saveUnlocked(_ desiredState: SharedHostStoreState, latest: SharedHostStoreLoadResult) throws {
        var resolvedState = if let baseline = lastObservedState, let latestState = latest.state {
            SharedHostStoreReconciliation.mergingLocalChanges(
                from: baseline,
                desired: desiredState,
                into: latestState
            )
        } else {
            // Without a prior observation there is no trustworthy intent
            // delta to merge. Preserve save()'s whole-state semantics.
            desiredState
        }
        // Sanitize in the store itself, so no caller (even one that
        // never loaded first) can persist duplicate IDs, invalid hosts,
        // or selections pointing at missing hosts.
        resolvedState = resolvedState.sanitized()
        try saveUnlocked(resolvedState, previousState: latest.state)
        // Merge the next delta relative to the caller's intended state. A
        // concurrent selection change or remote edit is not a local edit.
        lastObservedState = desiredState
    }

    /// Atomically saves `desiredState` only when the shared host list still
    /// equals `expectedHosts`, serialized against every other shared-store
    /// load/save in this process. Used by legacy recovery so a concurrent
    /// CloudKit host write between the check and save is never overwritten.
    /// Returns false (leaving state and markers untouched) when hosts changed.
    @discardableResult
    public func save(
        _ desiredState: SharedHostStoreState,
        ifHostListMatches expectedHosts: [HostConfig]
    ) throws -> Bool {
        try saveMatching(desiredState, hosts: expectedHosts, revision: nil)
    }

    @discardableResult
    public func save(
        _ desiredState: SharedHostStoreState,
        ifHostListMatches expectedHosts: [HostConfig],
        matchingRevision expectedRevision: UInt64
    ) throws -> Bool {
        try saveMatching(desiredState, hosts: expectedHosts, revision: expectedRevision)
    }

    private func saveMatching(
        _ desiredState: SharedHostStoreState, hosts expectedHosts: [HostConfig], revision expectedRevision: UInt64?
    ) throws -> Bool {
        try Self.atomicCoordinator.withLock {
            let latest = loadUnlocked()
            let currentHosts = latest.state.map { HostConfig.sanitizedHosts($0.hosts) } ?? []
            guard currentHosts == HostConfig.sanitizedHosts(expectedHosts) else { return false }
            if let expectedRevision,
               UInt64(max(0, defaults.integer(forKey: Self.revisionDefaultsKey))) != expectedRevision {
                return false
            }
            let resolvedState = desiredState.sanitized()
            try saveUnlocked(resolvedState, previousState: latest.state)
            lastObservedState = desiredState
            return true
        }
    }

    private func loadUnlocked() -> SharedHostStoreLoadResult {
        var encounteredUnreadableData = false
        if let data = defaults.data(forKey: SharedHostStoreKeys.current) {
            do {
                return SharedHostStoreLoadResult(state: try SharedHostStoreCodec.decode(data), source: .shared)
            } catch {
                encounteredUnreadableData = true
            }
        }

        if let data = defaults.data(forKey: legacyHostsKey) {
            do {
                let hosts = try Self.decodeLegacyHosts(data)
                return SharedHostStoreLoadResult(
                    state: SharedHostStoreState(
                        hosts: hosts,
                        primaryHostID: legacyPlatform == .macOS ? storedUUID(forKey: SharedHostStoreKeys.macPrimaryHostID) : nil,
                        selectedHostID: legacyPlatform == .iOS ? storedUUID(forKey: SharedHostStoreKeys.iOSSelectedHostID) : nil
                    ),
                    source: .legacy
                )
            } catch {
                encounteredUnreadableData = true
            }
        }

        return SharedHostStoreLoadResult(
            state: nil,
            source: encounteredUnreadableData ? .unreadable : .missing
        )
    }

    private func saveUnlocked(_ state: SharedHostStoreState, previousState: SharedHostStoreState?) throws {
        let sharedData = try SharedHostStoreCodec.encode(state)
        let legacyData = try Self.encodeLegacyHosts(state.hosts)
        defaults.set(sharedData, forKey: SharedHostStoreKeys.current)
        // Defaults can reject a write without throwing. A failed recovery
        // must leave the legacy mirror, selection and revisions untouched.
        guard defaults.data(forKey: SharedHostStoreKeys.current) == sharedData else {
            throw CocoaError(.fileWriteUnknown)
        }
        defaults.set(legacyData, forKey: legacyHostsKey)
        switch legacyPlatform {
        case .macOS:
            defaults.set(state.primaryHostID?.uuidString, forKey: SharedHostStoreKeys.macPrimaryHostID)
        case .iOS:
            defaults.set(state.selectedHostID?.uuidString, forKey: SharedHostStoreKeys.iOSSelectedHostID)
        }
        let nextRevision = defaults.integer(forKey: Self.revisionDefaultsKey) &+ 1
        defaults.set(nextRevision, forKey: Self.revisionDefaultsKey)
        let previousByID = Dictionary(
            uniqueKeysWithValues: HostConfig.sanitizedHosts(previousState?.hosts ?? []).map { ($0.id, $0) }
        )
        let rawRevisions = defaults.dictionary(forKey: Self.hostRevisionsDefaultsKey) ?? [:]
        // Keep only live IDs. A newly added ID starts at the store revision
        // so a delete and re-add cannot reuse an earlier confirmation token.
        var hostRevisions: [String: Int] = [:]
        for host in state.hosts {
            let key = host.id.uuidString
            if let previous = previousByID[host.id], let revision = rawRevisions[key] as? NSNumber {
                hostRevisions[key] = previous == host ? revision.intValue : revision.intValue &+ 1
            } else {
                hostRevisions[key] = nextRevision
            }
        }
        defaults.set(hostRevisions, forKey: Self.hostRevisionsDefaultsKey)
    }

    private var legacyHostsKey: String {
        switch legacyPlatform {
        case .macOS: SharedHostStoreKeys.macHosts
        case .iOS: SharedHostStoreKeys.iOSHosts
        }
    }

    private func storedUUID(forKey key: String) -> UUID? {
        defaults.string(forKey: key).flatMap(UUID.init(uuidString:))
    }

    private static func encodeLegacyHosts(_ hosts: [HostConfig]) throws -> Data {
        try JSONEncoder().encode(hosts)
    }

    private static func decodeLegacyHosts(_ data: Data) throws -> [HostConfig] {
        let decoder = JSONDecoder()
        decoder.nonConformingFloatDecodingStrategy = .convertFromString(
            positiveInfinity: "+Infinity",
            negativeInfinity: "-Infinity",
            nan: "NaN"
        )
        return try decoder.decode(LossyHostConfigArray.self, from: data).values
    }
}

private final class SharedHostStoreAtomicCoordinator: @unchecked Sendable {
    private let lock = NSLock()

    func withLock<T>(_ operation: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try operation()
    }
}

private struct Envelope: Codable {
    let schemaVersion: Int
    let hosts: [HostConfig]
    let primaryHostID: UUID?
    let selectedHostID: UUID?

    init(state: SharedHostStoreState) {
        schemaVersion = SharedHostStoreCodec.currentSchemaVersion
        hosts = state.hosts
        primaryHostID = state.primaryHostID
        selectedHostID = state.selectedHostID
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try container.decode(Int.self, forKey: .schemaVersion)
        guard schemaVersion == SharedHostStoreCodec.currentSchemaVersion else {
            throw SharedHostStoreCodecError.unsupportedSchemaVersion(schemaVersion)
        }
        hosts = try container.decode([LossyHostConfig].self, forKey: .hosts).compactMap(\.value)
        primaryHostID = try container.decodeIfPresent(UUID.self, forKey: .primaryHostID)
        selectedHostID = try container.decodeIfPresent(UUID.self, forKey: .selectedHostID)
    }

    var state: SharedHostStoreState {
        SharedHostStoreState(
            hosts: hosts,
            primaryHostID: primaryHostID,
            selectedHostID: selectedHostID
        )
    }
}

private struct LossyHostConfig: Decodable {
    let value: HostConfig?

    init(from decoder: Decoder) throws {
        value = try? HostConfig(from: decoder)
    }
}

private struct LossyHostConfigArray: Decodable {
    let values: [HostConfig]

    init(from decoder: Decoder) throws {
        var container = try decoder.unkeyedContainer()
        var decoded: [HostConfig] = []
        while !container.isAtEnd {
            decoded.append(contentsOf: try container.decode(LossyHostConfig.self).value.map { [$0] } ?? [])
        }
        values = decoded
    }
}
