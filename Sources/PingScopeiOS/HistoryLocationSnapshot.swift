import Foundation
import PingScopeCore

public struct PingScopeIOSHistoryLocationSnapshot: Equatable, Sendable {
    public var isTaggingEnabled: Bool
    public var isAuthorized: Bool
    public var fix: SampleLocation?
    /// When `fix` was obtained. Nil = unknown age (legacy paths attach as
    /// before); the enricher only stamps fixes within a freshness window.
    public var fixTimestamp: Date?
    public var networkInterface: String?
    public var networkName: String?
    public var isVPN: Bool

    public init(
        isTaggingEnabled: Bool = false,
        isAuthorized: Bool = false,
        fix: SampleLocation? = nil,
        fixTimestamp: Date? = nil,
        networkInterface: String? = nil,
        networkName: String? = nil,
        isVPN: Bool = false
    ) {
        self.isTaggingEnabled = isTaggingEnabled
        self.isAuthorized = isAuthorized
        self.fix = fix
        self.fixTimestamp = fixTimestamp
        self.networkInterface = networkInterface
        self.networkName = networkName
        self.isVPN = isVPN
    }
}

public final class PingScopeIOSHistoryLocationSnapshotStore: @unchecked Sendable {
    private let lock = NSLock()
    private var value: PingScopeIOSHistoryLocationSnapshot
    private var networkRevision: UInt64 = 0

    public init(snapshot: PingScopeIOSHistoryLocationSnapshot = .init()) {
        value = snapshot
    }

    public func snapshot() -> PingScopeIOSHistoryLocationSnapshot {
        lock.withLock { value }
    }

    public var networkGeneration: UInt64 {
        lock.withLock { networkRevision }
    }

    public func update(_ snapshot: PingScopeIOSHistoryLocationSnapshot) {
        lock.withLock {
            networkRevision &+= 1
            value = snapshot
        }
    }

    public func updateTagging(enabled: Bool, authorized: Bool) {
        lock.withLock {
            value.isTaggingEnabled = enabled
            value.isAuthorized = authorized
        }
    }

    public func updateFix(_ fix: SampleLocation?) {
        lock.withLock {
            value.fix = fix
            if fix == nil { value.fixTimestamp = nil }
        }
    }

    public func updateFix(_ fix: SampleLocation?, timestamp: Date?) {
        lock.withLock {
            value.fix = fix
            value.fixTimestamp = timestamp
        }
    }

    public func updateNetwork(interface: String?, name: String?, isVPN: Bool) {
        lock.withLock {
            networkRevision &+= 1
            value.networkInterface = interface
            value.networkName = name
            value.isVPN = isVPN
        }
    }

    public func updateNetworkName(_ name: String, ifInterfaceMatches interface: String) {
        let normalized = NetworkInterfaceNormalizer.normalize(interface)
        lock.withLock {
            guard NetworkInterfaceNormalizer.normalize(value.networkInterface) == normalized else { return }
            value.networkName = name
        }
    }

    public func clearNetworkName(ifInterfaceMatches interface: String) {
        let normalized = NetworkInterfaceNormalizer.normalize(interface)
        lock.withLock {
            guard NetworkInterfaceNormalizer.normalize(value.networkInterface) == normalized else { return }
            value.networkName = nil
        }
    }

    public func updateFetchedWiFiName(
        _ name: String,
        hasWiFiInfoEntitlement: Bool,
        authorization: PingScopeIOSHistoryLocationAuthorization,
        networkGeneration: UInt64
    ) {
        lock.withLock {
            guard networkGeneration == networkRevision,
                  PingScopeIOSWiFiNameReadPolicy.isAllowed(
                    hasWiFiInfoEntitlement: hasWiFiInfoEntitlement,
                    authorization: authorization,
                    networkInterface: value.networkInterface
                  ) else { return }
            value.networkName = name
        }
    }

    public func makeHistorySampleEnricher() -> PingScopeIOSHistorySampleEnricher {
        { [self] result in
            let current = snapshot()
            // Network label is captured on EVERY sample, independent of location
            // tagging/authorization. Name falls back to the interface's display
            // name when the platform did not supply an explicit name (e.g. SSID).
            let normalizedInterface = NetworkInterfaceNormalizer.normalize(current.networkInterface)
            let resolvedName = current.networkName ?? normalizedInterface.map(NetworkInterfaceNormalizer.displayName(for:))

            var enriched = result
            enriched.networkInterface = normalizedInterface
            enriched.networkName = resolvedName
            enriched.isVPN = current.isVPN

            // A coordinate is only attached when tagging is enabled, authorized,
            // and a fix is available; otherwise only the network label is stamped.
            // Stale fixes (older than 5 minutes at sample time) are not stamped:
            // after travel they would pin current samples to an old coordinate.
            let fixIsFresh = current.fixTimestamp.map {
                let age = result.timestamp.timeIntervalSince($0)
                return age >= -60 && age <= 300
            } ?? true
            if current.isTaggingEnabled,
               current.isAuthorized,
               fixIsFresh,
               let fix = current.fix,
               let location = SampleLocation(
                   latitude: fix.latitude,
                   longitude: fix.longitude,
                   horizontalAccuracy: fix.horizontalAccuracy,
                   networkName: resolvedName,
                   networkInterface: normalizedInterface
               ) {
                enriched.location = location
            }
            return enriched
        }
    }

}

public struct PingScopeIOSHistoryLocationFixCandidate: Equatable, Sendable {
    public var latitude: Double
    public var longitude: Double
    public var horizontalAccuracy: Double?
    public var timestamp: Date?

    public init(latitude: Double, longitude: Double, horizontalAccuracy: Double? = nil, timestamp: Date? = nil) {
        self.latitude = latitude
        self.longitude = longitude
        self.horizontalAccuracy = horizontalAccuracy
        self.timestamp = timestamp
    }
}

public enum PingScopeIOSHistoryLocationFixReducer {
    public static func latestValidFix(
        from candidates: [PingScopeIOSHistoryLocationFixCandidate],
        preserving previous: SampleLocation?
    ) -> SampleLocation? {
        latestValidFixWithTimestamp(from: candidates, preserving: previous).fix
    }

    public static func latestValidFixWithTimestamp(
        from candidates: [PingScopeIOSHistoryLocationFixCandidate],
        preserving previous: SampleLocation?,
        preservingTimestamp: Date? = nil,
        now: Date = Date()
    ) -> (fix: SampleLocation?, timestamp: Date?) {
        var resolved = (fix: previous, timestamp: preservingTimestamp)
        let latestAcceptable = now.addingTimeInterval(60)
        for candidate in candidates {
            // A cached fix from before a backward clock correction must not
            // replace a current fix or reintroduce an unusable future date.
            if let timestamp = candidate.timestamp, timestamp > latestAcceptable { continue }
            if let fix = SampleLocation(
                latitude: candidate.latitude,
                longitude: candidate.longitude,
                horizontalAccuracy: candidate.horizontalAccuracy
            ) {
                // Cached callbacks can arrive after a newer fix. Normally an
                // older or undated candidate cannot replace a known-age fix.
                // Untimestamped legacy batches still use input order.
                if resolved.fix != nil, let timestamp = resolved.timestamp {
                    guard let candidateTimestamp = candidate.timestamp else { continue }
                    if timestamp > latestAcceptable {
                        // Only a fix inside the existing freshness window can
                        // recover from a retained timestamp on the old clock.
                        guard candidateTimestamp >= now.addingTimeInterval(-300) else { continue }
                    } else {
                        guard candidateTimestamp > timestamp else { continue }
                    }
                }
                resolved = (fix, candidate.timestamp)
            }
        }
        return resolved
    }
}

public enum PingScopeIOSHistoryLocationAuthorization: Equatable, Sendable {
    case undetermined
    case denied
    case restricted
    case whenInUse
    case always
}

public enum PingScopeIOSWiFiNameReadPolicy {
    public static func isAllowed(
        hasWiFiInfoEntitlement: Bool,
        authorization: PingScopeIOSHistoryLocationAuthorization,
        networkInterface: String?
    ) -> Bool {
        guard hasWiFiInfoEntitlement else { return false }
        guard authorization == .whenInUse || authorization == .always else { return false }
        return NetworkInterfaceNormalizer.normalize(networkInterface) == "wifi"
    }
}

public enum PingScopeIOSHistoryLocationAccuracy: Equatable, Sendable {
    case keepAlive
    case tagging
}

public struct PingScopeIOSHistoryLocationPolicy: Equatable, Sendable {
    public var updatesActive: Bool
    public var backgroundActive: Bool
    public var accuracy: PingScopeIOSHistoryLocationAccuracy?

    public init(
        updatesActive: Bool,
        backgroundActive: Bool,
        accuracy: PingScopeIOSHistoryLocationAccuracy?
    ) {
        self.updatesActive = updatesActive
        self.backgroundActive = backgroundActive
        self.accuracy = accuracy
    }

    public static let inactive = Self(updatesActive: false, backgroundActive: false, accuracy: nil)

    public static func reduce(
        keepAliveEnabled: Bool,
        taggingEnabled: Bool,
        monitoringActive: Bool,
        authorization: PingScopeIOSHistoryLocationAuthorization
    ) -> Self {
        guard monitoringActive else { return .inactive }
        let keepAliveActive = keepAliveEnabled && authorization == .always
        let taggingActive = taggingEnabled && (authorization == .whenInUse || authorization == .always)
        guard keepAliveActive || taggingActive else { return .inactive }
        return Self(
            updatesActive: true,
            backgroundActive: keepAliveActive,
            accuracy: taggingActive ? .tagging : .keepAlive
        )
    }
}

public enum PingScopeIOSHistoryLocationEvent: Equatable, Sendable {
    case setState(keepAliveEnabled: Bool, taggingEnabled: Bool, monitoringActive: Bool)
    case refreshFixIfNeeded(lastFixAt: Date?, now: Date)
    case requestTaggingAuthorization
    case requestKeepAliveAuthorization
    case authorizationChanged(PingScopeIOSHistoryLocationAuthorization)
}

public enum PingScopeIOSHistoryLocationCommand: Equatable, Sendable {
    case requestWhenInUseAuthorization
    case requestAlwaysAuthorization
    case configureAccuracy(PingScopeIOSHistoryLocationAccuracy)
    case setBackgroundUpdates(Bool)
    case startUpdatingLocation
    case startMonitoringSignificantLocationChanges
    case stopUpdatingLocation
}

public struct PingScopeIOSHistoryLocationStateMachine: Sendable {
    public private(set) var authorization: PingScopeIOSHistoryLocationAuthorization
    public private(set) var policy: PingScopeIOSHistoryLocationPolicy = .inactive
    private var keepAliveEnabled = false
    private var taggingEnabled = false
    private var monitoringActive = false
    private var pendingAlwaysEscalation = false
    private var lastFixRefreshAt: Date?

    public init(authorization: PingScopeIOSHistoryLocationAuthorization) {
        self.authorization = authorization
    }

    public mutating func handle(
        _ event: PingScopeIOSHistoryLocationEvent
    ) -> [PingScopeIOSHistoryLocationCommand] {
        var authorizationCommands: [PingScopeIOSHistoryLocationCommand] = []
        switch event {
        case let .refreshFixIfNeeded(lastFixAt, now):
            return fixRefreshCommands(lastFixAt: lastFixAt, now: now)
        case let .setState(keepAliveEnabled, taggingEnabled, monitoringActive):
            self.keepAliveEnabled = keepAliveEnabled
            self.taggingEnabled = taggingEnabled
            self.monitoringActive = monitoringActive
            if !keepAliveEnabled {
                pendingAlwaysEscalation = false
            }
        case .requestTaggingAuthorization:
            if authorization == .undetermined {
                authorizationCommands.append(.requestWhenInUseAuthorization)
            }
        case .requestKeepAliveAuthorization:
            switch authorization {
            case .undetermined:
                pendingAlwaysEscalation = true
                authorizationCommands.append(.requestWhenInUseAuthorization)
            case .whenInUse:
                pendingAlwaysEscalation = false
                authorizationCommands.append(.requestAlwaysAuthorization)
            case .denied, .restricted, .always:
                pendingAlwaysEscalation = false
            }
        case let .authorizationChanged(authorization):
            self.authorization = authorization
            if pendingAlwaysEscalation, authorization == .whenInUse {
                pendingAlwaysEscalation = false
                authorizationCommands.append(.requestAlwaysAuthorization)
            } else if authorization != .undetermined {
                pendingAlwaysEscalation = false
            }
        }

        let nextPolicy = PingScopeIOSHistoryLocationPolicy.reduce(
            keepAliveEnabled: keepAliveEnabled,
            taggingEnabled: taggingEnabled,
            monitoringActive: monitoringActive,
            authorization: authorization
        )
        let transitionCommands = commands(from: policy, to: nextPolicy)
        policy = nextPolicy
        if nextPolicy.accuracy != .tagging {
            lastFixRefreshAt = nil
        }
        return authorizationCommands + transitionCommands
    }

    private mutating func fixRefreshCommands(
        lastFixAt: Date?,
        now: Date
    ) -> [PingScopeIOSHistoryLocationCommand] {
        guard policy.updatesActive, policy.accuracy == .tagging else { return [] }
        // Distance filtering need not deliver another fix while stationary.
        // Reacquire before the five-minute freshness limit; failed acquisition
        // retries are bounded to the same four-minute interval.
        let refreshInterval: TimeInterval = 240
        if let lastFixAt {
            let age = now.timeIntervalSince(lastFixAt)
            guard age >= refreshInterval || age < -60 else { return [] }
        }
        if let lastFixRefreshAt {
            let sinceRefresh = now.timeIntervalSince(lastFixRefreshAt)
            if sinceRefresh >= 0, sinceRefresh < refreshInterval { return [] }
        }
        lastFixRefreshAt = now
        // Core Location documents stop/start as producing a new initial fix;
        // requestLocation() does nothing while standard updates are running.
        return [.stopUpdatingLocation, .startUpdatingLocation]
    }

    private func commands(
        from previous: PingScopeIOSHistoryLocationPolicy,
        to next: PingScopeIOSHistoryLocationPolicy
    ) -> [PingScopeIOSHistoryLocationCommand] {
        guard previous != next else { return [] }
        var commands: [PingScopeIOSHistoryLocationCommand] = []
        if next.updatesActive, next.accuracy != previous.accuracy, let accuracy = next.accuracy {
            commands.append(.configureAccuracy(accuracy))
        }
        if next.backgroundActive != previous.backgroundActive {
            commands.append(.setBackgroundUpdates(next.backgroundActive))
        }
        if next.updatesActive != previous.updatesActive {
            commands.append(next.updatesActive ? startCommand(for: next) : .stopUpdatingLocation)
        } else if next.updatesActive, next.accuracy != previous.accuracy {
            commands.append(.stopUpdatingLocation)
            commands.append(startCommand(for: next))
        }
        return commands
    }

    private func startCommand(
        for policy: PingScopeIOSHistoryLocationPolicy
    ) -> PingScopeIOSHistoryLocationCommand {
        policy.accuracy == .keepAlive
            ? .startMonitoringSignificantLocationChanges
            : .startUpdatingLocation
    }
}
