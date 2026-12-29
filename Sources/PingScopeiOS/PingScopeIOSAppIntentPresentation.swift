import Foundation
import PingScopeCore

public enum PingScopeIOSControlKind {
    public static let monitoring = "com.hadm.pingscope.monitoring-control"
    public static let status = "com.hadm.pingscope.status-control"
}

public struct PingScopeIOSIntentHostReference: Codable, Equatable, Sendable {
    public let id: UUID?
    public let name: String?

    public init(id: UUID? = nil, name: String? = nil) {
        self.id = id
        self.name = name
    }
}

public enum PingScopeIOSIntentHostResolution: Equatable, Sendable {
    case found(HostConfig)
    case notFound
}

public enum PingScopeIOSIntentHostResolver {
    public static func resolve(
        _ reference: PingScopeIOSIntentHostReference,
        in hosts: [HostConfig]
    ) -> PingScopeIOSIntentHostResolution {
        if let id = reference.id {
            return hosts.first(where: { $0.id == id }).map(PingScopeIOSIntentHostResolution.found) ?? .notFound
        }
        guard let normalizedName = reference.name.map(normalized), !normalizedName.isEmpty else {
            return .notFound
        }
        return hosts.first(where: { normalized($0.displayName) == normalizedName })
            .map(PingScopeIOSIntentHostResolution.found) ?? .notFound
    }

    private static func normalized(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }
}

public struct PingScopeIOSIntentHostStatus: Equatable, Sendable {
    public let hostID: UUID
    public let name: String
    public let status: HealthStatus
    public let latencyMilliseconds: Double?

    fileprivate var roundedLatency: Int? {
        guard let latencyMilliseconds, latencyMilliseconds >= 0 else { return nil }
        return Int(exactly: latencyMilliseconds.rounded())
    }

    public init(
        hostID: UUID,
        name: String,
        status: HealthStatus,
        latencyMilliseconds: Double?
    ) {
        self.hostID = hostID
        self.name = name
        self.status = status
        self.latencyMilliseconds = latencyMilliseconds
    }
}

public enum PingScopeIOSStatusIntentMode: Equatable, Sendable {
    case empty
    case monitoringOff
    case focused
    case allHosts
}

public struct PingScopeIOSStatusIntentProjection: Equatable, Sendable {
    public let mode: PingScopeIOSStatusIntentMode
    public let title: String
    public let summary: String
    public let hosts: [PingScopeIOSIntentHostStatus]
    public let outputText: String

    public init(snapshot: WidgetSnapshot?, now: Date = Date()) {
        // Widgets tolerate clock skew, but controls must never report a future state.
        guard let snapshot, !snapshot.hosts.isEmpty,
              snapshot.generatedAt <= now, !snapshot.isStale(at: now) else {
            mode = .empty
            title = "PingScope"
            summary = "No monitoring data"
            outputText = summary
            hosts = []
            return
        }

        let healthByHostID = Dictionary(snapshot.health.map { ($0.hostID, $0) }, uniquingKeysWith: { _, last in last })
        hosts = snapshot.hosts.map { host in
            let health = healthByHostID[host.id]
            return PingScopeIOSIntentHostStatus(
                hostID: host.id,
                name: host.displayName,
                status: health?.status ?? .noData,
                latencyMilliseconds: health?.latencyMilliseconds
            )
        }
        let primaryIndex = snapshot.hosts.firstIndex { $0.id == snapshot.primaryHostID }
            ?? snapshot.hosts.firstIndex(where: \.isPrimary)
            ?? snapshot.hosts.startIndex
        let primary = hosts[primaryIndex]
        title = snapshot.monitoring?.scope == .allHosts ? "All Hosts" : primary.name

        guard snapshot.monitoring?.isActive == true else {
            mode = .monitoringOff
            summary = "Monitoring is off"
            outputText = "\(title) — \(summary)"
            return
        }

        switch snapshot.monitoring?.scope {
        case .allHosts:
            mode = .allHosts
            summary = "\(hosts.count) hosts · \(Self.statusLabel(Self.aggregateStatus(hosts.map(\.status))))"
            outputText = "All Hosts — \(hosts.map(Self.hostOutput).joined(separator: "; "))"
        case .focused, .none:
            mode = .focused
            summary = Self.hostSummary(primary)
            outputText = Self.hostOutput(primary)
        }
    }

    private static func hostSummary(_ host: PingScopeIOSIntentHostStatus) -> String {
        let status = statusLabel(host.status)
        guard let latency = host.roundedLatency else { return status }
        return "\(status) · \(latency) ms"
    }

    private static func hostOutput(_ host: PingScopeIOSIntentHostStatus) -> String {
        let status = statusLabel(host.status)
        guard let latency = host.roundedLatency else {
            return "\(host.name): \(status)"
        }
        return "\(host.name): \(status), \(latency) ms"
    }

    private static func aggregateStatus(_ statuses: [HealthStatus]) -> HealthStatus {
        if statuses.contains(.down) { return .down }
        if statuses.contains(.degraded) { return .degraded }
        if statuses.contains(.healthy) { return .healthy }
        return .noData
    }

    static func statusLabel(_ status: HealthStatus) -> String {
        switch status {
        case .noData: "No Data"
        case .healthy: "Healthy"
        case .degraded: "Degraded"
        case .down: "Down"
        }
    }
}

public enum PingScopeIOSIntentRequest: Codable, Equatable, Sendable {
    case start(hostID: UUID?)
    case stop

    // Explicit Codable: this enum shares the `pendingIntentCommand` key with
    // the widget extension's payload-free `PingScopeExtensionIntentRequest`.
    // The synthesized formats happen to cross-decode today, but that is an
    // accident of two independent declarations. Accept both wire forms
    // (keyed object and plain string) so either writer stays readable, and
    // keep encoding the established keyed form so stored commands and the
    // in-app Siri path are unchanged.
    public init(from decoder: Decoder) throws {
        if let raw = try? decoder.singleValueContainer().decode(String.self) {
            switch raw {
            case "start": self = .start(hostID: nil); return
            case "stop": self = .stop; return
            default:
                throw DecodingError.dataCorruptedError(
                    in: try decoder.singleValueContainer(),
                    debugDescription: "Unknown intent request \(raw)"
                )
            }
        }
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if container.contains(.stop) {
            self = .stop
            return
        }
        let payload = try container.nestedContainer(keyedBy: StartPayloadKeys.self, forKey: .start)
        self = .start(hostID: try payload.decodeIfPresent(UUID.self, forKey: .hostID))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .stop:
            try container.encode(EmptyPayload(), forKey: .stop)
        case .start(let hostID):
            var payload = container.nestedContainer(keyedBy: StartPayloadKeys.self, forKey: .start)
            try payload.encodeIfPresent(hostID, forKey: .hostID)
        }
    }

    private enum CodingKeys: String, CodingKey { case start, stop }
    private enum StartPayloadKeys: String, CodingKey { case hostID }
    private struct EmptyPayload: Encodable {}
}

public final class PingScopeIOSIntentCommandStore: @unchecked Sendable {
    public static let defaultKey = "PingScope.iOS.pendingIntentCommand"

    private let defaults: UserDefaults
    private let key: String
    private let isAvailable: Bool
    private let lock = NSLock()

    public init(
        suiteName: String = WidgetSnapshotStore.defaultSuiteName,
        key: String = defaultKey
    ) {
        if let defaults = UserDefaults(suiteName: suiteName) {
            self.defaults = defaults
            self.isAvailable = true
        } else {
            self.defaults = .standard
            self.isAvailable = false
        }
        self.key = key
    }

    public init(defaults: UserDefaults, key: String = defaultKey) {
        self.defaults = defaults
        self.key = key
        self.isAvailable = true
    }

    @discardableResult
    public func enqueue(_ request: PingScopeIOSIntentRequest) -> Bool {
        guard isAvailable, let data = try? JSONEncoder().encode(request) else { return false }
        lock.withLock {
            defaults.set(data, forKey: key)
        }
        return true
    }

    public func takePending() -> PingScopeIOSIntentRequest? {
        guard isAvailable else { return nil }
        return lock.withLock {
            guard let data = defaults.data(forKey: key) else { return nil }
            // Decode before consuming: a payload written by another build or
            // the widget extension must not be destroyed by a failed decode.
            // Undecodable bytes stay queued (the next enqueue overwrites the
            // single slot) rather than being silently dropped here.
            guard let request = try? JSONDecoder().decode(PingScopeIOSIntentRequest.self, from: data) else {
                return nil
            }
            defaults.removeObject(forKey: key)
            return request
        }
    }
}

public struct PingScopeIOSIntentMonitoringState: Equatable, Sendable {
    public let scope: PingScopeIOSHostScope
    public let selectedHostID: UUID
    public let isMonitoring: Bool

    public init(scope: PingScopeIOSHostScope, selectedHostID: UUID, isMonitoring: Bool) {
        self.scope = scope
        self.selectedHostID = selectedHostID
        self.isMonitoring = isMonitoring
    }
}

public enum PingScopeIOSIntentAction: Equatable, Sendable {
    case startFocused(UUID)
    case startAllHosts
    case switchToFocused(UUID)
    case stop
    case none
}

public enum PingScopeIOSIntentActionDecision {
    public static func decide(
        request: PingScopeIOSIntentRequest,
        current: PingScopeIOSIntentMonitoringState
    ) -> PingScopeIOSIntentAction {
        switch request {
        case .stop:
            // A control or shortcut can launch an idle process just to
            // stop monitoring. Persist that choice for subsequent launches.
            return .stop
        case .start(let requestedHostID):
            guard let requestedHostID else {
                guard !current.isMonitoring else { return .none }
                return current.scope == .allHosts ? .startAllHosts : .startFocused(current.selectedHostID)
            }
            if current.isMonitoring {
                guard current.scope != .focused || current.selectedHostID != requestedHostID else { return .none }
                return .switchToFocused(requestedHostID)
            }
            return .startFocused(requestedHostID)
        }
    }
}

public struct PingScopeIOSControlStateProjection: Equatable, Sendable {
    public let isMonitoring: Bool
    public let statusText: String
    public let symbolName: String

    public init(isMonitoring: Bool, statusText: String, symbolName: String) {
        self.isMonitoring = isMonitoring
        self.statusText = statusText
        self.symbolName = symbolName
    }

    public init(snapshot: WidgetSnapshot?, now: Date = Date()) {
        let status = PingScopeIOSStatusIntentProjection(snapshot: snapshot, now: now)
        isMonitoring = status.mode == .focused || status.mode == .allHosts
        symbolName = isMonitoring ? "wave.3.right.circle.fill" : "wave.3.right.circle"
        switch status.mode {
        case .empty:
            statusText = status.summary
        case .monitoringOff:
            statusText = "\(status.title) · Off"
        case .focused:
            statusText = "\(status.title) · \(status.summary)"
        case .allHosts:
            statusText = status.summary
        }
    }
}
