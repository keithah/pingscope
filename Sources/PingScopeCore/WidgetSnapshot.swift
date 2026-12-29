import Foundation

public struct WidgetSnapshot: Codable, Equatable, Sendable {
    public var version: Int
    public var primaryHostID: UUID?
    public var hosts: [WidgetHost]
    public var health: [WidgetHostHealth]
    public var recentSamples: [WidgetSample]
    public var networkStatus: NetworkConnectivityStatus
    public var generatedAt: Date
    public var monitoring: WidgetMonitoringContext?

    public init(
        version: Int = 1,
        primaryHostID: UUID?,
        hosts: [WidgetHost],
        health: [WidgetHostHealth],
        recentSamples: [WidgetSample],
        networkStatus: NetworkConnectivityStatus,
        generatedAt: Date = Date(),
        monitoring: WidgetMonitoringContext? = nil
    ) {
        self.version = version
        self.primaryHostID = primaryHostID
        self.hosts = hosts
        self.health = health
        self.recentSamples = recentSamples
        self.networkStatus = networkStatus
        self.generatedAt = generatedAt
        self.monitoring = monitoring
    }

    public static func make(
        from snapshot: RuntimeSnapshot,
        networkStatus: NetworkConnectivityStatus = .connected,
        sampleLimitPerHost: Int = 60,
        generatedAt: Date = Date()
    ) -> WidgetSnapshot {
        let enabledHosts = snapshot.hosts.filter { $0.isEnabled && $0.hasSupportedMethod }
        let primaryHostID = snapshot.primaryHostID.flatMap { id in
            enabledHosts.contains { $0.id == id } ? id : nil
        } ?? HostConfig.preferredPrimary(in: enabledHosts)?.id
        let hosts = enabledHosts.map {
            WidgetHost(
                id: $0.id,
                displayName: $0.displayName,
                address: $0.address,
                method: $0.method,
                port: $0.port,
                isPrimary: $0.id == primaryHostID,
                displayColor: WidgetHostDisplayColor(
                    resolvedColor: ResolvedHostDisplayColor(hostID: $0.id, displayColor: $0.displayColor)
                )
            )
        }

        let health = enabledHosts.map { host in
            let hostHealth = snapshot.healthByHost[host.id] ?? HostHealth(hostID: host.id, thresholds: host.thresholds)
            return WidgetHostHealth(
                hostID: host.id,
                status: hostHealth.status,
                latencyMilliseconds: hostHealth.latestResult?.latency?.milliseconds,
                consecutiveFailureCount: hostHealth.consecutiveFailureCount,
                failureReason: hostHealth.latestResult?.failureReason,
                latestResultAt: hostHealth.latestResult?.timestamp
            )
        }

        let limit = max(1, sampleLimitPerHost)
        let samples = enabledHosts.flatMap { host in
            snapshot.samplesByHost[host.id]?.recentSamples(limit: limit).map(WidgetSample.init(result:)) ?? []
        }
        .sorted { lhs, rhs in
            if lhs.timestamp == rhs.timestamp {
                return lhs.id.uuidString < rhs.id.uuidString
            }
            return lhs.timestamp < rhs.timestamp
        }

        return WidgetSnapshot(
            primaryHostID: primaryHostID,
            hosts: hosts,
            health: health,
            recentSamples: samples,
            networkStatus: networkStatus,
            generatedAt: generatedAt
        )
    }

    public static let empty = WidgetSnapshot(
        primaryHostID: nil,
        hosts: [],
        health: [],
        recentSamples: [],
        networkStatus: .connected
    )

    public var isStale: Bool {
        isStale(at: Date())
    }

    public func isStale(at date: Date) -> Bool {
        let age = date.timeIntervalSince(generatedAt)
        // Match WidgetContentFreshness across the app and extension targets.
        // Controls separately disallow any future timestamp before an action.
        return !(-60..<(60 * 60)).contains(age)
    }

    public func hasSameContent(as other: WidgetSnapshot?) -> Bool {
        guard let other else { return false }
        return hasSameWidgetState(as: other)
            && recentSamples == other.recentSamples
    }

    public func hasSameWidgetState(as other: WidgetSnapshot?) -> Bool {
        guard let other else { return false }
        return version == other.version
            && primaryHostID == other.primaryHostID
            && hosts == other.hosts
            && health.count == other.health.count
            && zip(health, other.health).allSatisfy { $0.hasSameWidgetState(as: $1) }
            && networkStatus == other.networkStatus
            && monitoring == other.monitoring
    }
}

public enum WidgetMonitoringScope: String, Codable, Equatable, Sendable {
    case focused
    case allHosts
}

public struct WidgetMonitoringContext: Codable, Equatable, Sendable {
    public var isActive: Bool
    public var scope: WidgetMonitoringScope

    public init(isActive: Bool, scope: WidgetMonitoringScope) {
        self.isActive = isActive
        self.scope = scope
    }
}

public struct WidgetHost: Codable, Equatable, Sendable {
    public var id: UUID
    public var displayName: String
    public var address: String
    public var method: PingMethod
    public var port: UInt16?
    public var isPrimary: Bool
    public var displayColor: WidgetHostDisplayColor?

    public init(
        id: UUID,
        displayName: String,
        address: String,
        method: PingMethod,
        port: UInt16?,
        isPrimary: Bool,
        displayColor: WidgetHostDisplayColor? = nil
    ) {
        self.id = id
        self.displayName = displayName
        self.address = address
        self.method = method
        self.port = port
        self.isPrimary = isPrimary
        self.displayColor = displayColor
    }
}

public struct WidgetHostDisplayColor: Codable, Equatable, Sendable {
    public var light: HostDisplayColor
    public var dark: HostDisplayColor

    public init(light: HostDisplayColor, dark: HostDisplayColor) {
        self.light = light
        self.dark = dark
    }

    public init(resolvedColor: ResolvedHostDisplayColor) {
        light = resolvedColor.components(for: .light)
        dark = resolvedColor.components(for: .dark)
    }
}

public struct WidgetHostHealth: Codable, Equatable, Sendable {
    public var hostID: UUID
    public var status: HealthStatus
    public var latencyMilliseconds: Double?
    public var consecutiveFailureCount: Int
    public var failureReason: FailureReason?
    public var latestResultAt: Date?

    public init(
        hostID: UUID,
        status: HealthStatus,
        latencyMilliseconds: Double?,
        consecutiveFailureCount: Int,
        failureReason: FailureReason?,
        latestResultAt: Date?
    ) {
        self.hostID = hostID
        self.status = status
        self.latencyMilliseconds = latencyMilliseconds
        self.consecutiveFailureCount = consecutiveFailureCount
        self.failureReason = failureReason
        self.latestResultAt = latestResultAt
    }

    /// Equality for publish throttling: ignores the per-ping volatile fields
    /// (`latencyMilliseconds`, `latestResultAt`, `consecutiveFailureCount`).
    /// Including them would mark the widget state changed on every ping and
    /// defeat the heartbeat/timeline-reload throttles entirely.
    public func hasSameWidgetState(as other: WidgetHostHealth) -> Bool {
        hostID == other.hostID
            && status == other.status
            && failureReason == other.failureReason
    }
}

public struct WidgetSample: Codable, Equatable, Sendable {
    public var id: UUID
    public var hostID: UUID
    public var timestamp: Date
    public var latencyMilliseconds: Double?
    public var failureReason: FailureReason?

    public init(result: PingResult) {
        self.id = result.id
        self.hostID = result.hostID
        self.timestamp = result.timestamp
        self.latencyMilliseconds = result.latency?.milliseconds
        self.failureReason = result.failureReason
    }
}

public actor WidgetSnapshotStore {
    /// macOS sandboxed apps use the classic team-prefixed app-group form; iOS
    /// requires (and provisioning only accepts) a `group.`-prefixed identifier.
    /// Keep `Provider.groupIdentifier` in the widget extension in sync -- the
    /// widget does not link PingScopeCore.
    #if os(macOS)
    public static let defaultSuiteName = "6R7S5GA944.group.com.hadm.PingScope"
    #else
    public static let defaultSuiteName = "group.com.hadm.pingscope"
    #endif
    public static let defaultKey = "PingScopeWidgetSnapshot"
    public static let legacyKey = "widgetData"

    private let defaults: UserDefaults
    private let key: String
    private let logger: (@Sendable (String) -> Void)?
    private let isAvailable: Bool

    public init(
        suiteName: String? = defaultSuiteName,
        key: String = defaultKey,
        logger: (@Sendable (String) -> Void)? = nil
    ) {
        if let suiteName, let suite = UserDefaults(suiteName: suiteName) {
            self.defaults = suite
            self.isAvailable = true
        } else {
            self.defaults = .standard
            self.isAvailable = suiteName == nil
        }
        self.key = key
        self.logger = logger
    }

    public init(defaults: UserDefaults, key: String = defaultKey, logger: (@Sendable (String) -> Void)? = nil) {
        self.defaults = defaults
        self.key = key
        self.logger = logger
        self.isAvailable = true
    }

    @discardableResult
    public func save(_ snapshot: WidgetSnapshot) async -> Bool {
        guard isAvailable else {
            logger?("widget snapshot save skipped: app group unavailable")
            return false
        }
        let encoder = JSONEncoder.widgetSnapshotEncoder
        let data: Data
        do {
            data = try encoder.encode(snapshot)
        } catch {
            logger?("widget snapshot encode failed: \(error)")
            return false
        }
        defaults.set(data, forKey: key)
        // Refresh the legacy blob on every save: it is the widget's fallback
        // when the primary snapshot fails to decode, and a write-once blob
        // would freeze that fallback at first-install data forever.
        do {
            let legacyData = try encoder.encode(LegacyWidgetData(snapshot: snapshot))
            defaults.set(legacyData, forKey: Self.legacyKey)
        } catch {
            logger?("legacy widget snapshot encode failed: \(error)")
        }
        return true
    }

    public func load() async -> WidgetSnapshot? {
        guard let data = defaults.data(forKey: key) else { return nil }
        do {
            return try JSONDecoder.widgetSnapshotDecoder.decode(WidgetSnapshot.self, from: data)
        } catch {
            logger?("widget snapshot decode failed: \(error)")
            return nil
        }
    }

    public func delete() async {
        defaults.removeObject(forKey: key)
        defaults.removeObject(forKey: Self.legacyKey)
    }
}

private struct LegacyWidgetData: Codable, Equatable, Sendable {
    var version: Int = 1
    var results: [SimplifiedPingResult]
    var hosts: [SimplifiedHost]
    var lastUpdate: Date

    init(snapshot: WidgetSnapshot) {
        let latestByHost = snapshot.recentSamples.reduce(into: [UUID: WidgetSample]()) { latest, sample in
            if let current = latest[sample.hostID], current.timestamp >= sample.timestamp {
                return
            }
            latest[sample.hostID] = sample
        }
        let healthByHost = Dictionary(
            snapshot.health.map { ($0.hostID, $0) },
            uniquingKeysWith: { _, latest in latest }
        )
        self.hosts = snapshot.hosts.map {
            SimplifiedHost(id: $0.id, name: $0.displayName, address: $0.address)
        }
        self.results = snapshot.hosts.map { host in
            let latest = latestByHost[host.id]
            let health = healthByHost[host.id]
            if let health, let latestResultAt = health.latestResultAt,
               latest.map({ latestResultAt >= $0.timestamp }) ?? true {
                return SimplifiedPingResult(
                    hostID: host.id,
                    latencyMS: health.latencyMilliseconds,
                    isSuccess: health.failureReason == nil && health.latencyMilliseconds != nil,
                    timestamp: latestResultAt
                )
            }
            return SimplifiedPingResult(
                hostID: host.id,
                latencyMS: latest == nil ? health?.latencyMilliseconds : latest?.latencyMilliseconds,
                isSuccess: latest?.failureReason == nil && latest?.latencyMilliseconds != nil,
                timestamp: latest?.timestamp ?? health?.latestResultAt ?? snapshot.generatedAt
            )
        }
        self.lastUpdate = snapshot.generatedAt
    }

    struct SimplifiedPingResult: Codable, Equatable, Sendable {
        var hostID: UUID
        var latencyMS: Double?
        var isSuccess: Bool
        var timestamp: Date
    }

    struct SimplifiedHost: Codable, Equatable, Sendable {
        var id: UUID
        var name: String
        var address: String
    }
}

private extension JSONEncoder {
    static var widgetSnapshotEncoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }
}

private extension JSONDecoder {
    static var widgetSnapshotDecoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
