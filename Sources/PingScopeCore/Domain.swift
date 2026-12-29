import Foundation
import Network

public enum NetworkTier: String, CaseIterable, Codable, Equatable, Sendable {
    case localGateway
    case ispEdge
    case upstream
    case remoteService

    public var depth: Int {
        switch self {
        case .localGateway: 0
        case .ispEdge: 1
        case .upstream: 2
        case .remoteService: 3
        }
    }

    public var displayName: String {
        switch self {
        case .localGateway: "Router / gateway"
        case .ispEdge: "ISP / modem path"
        case .upstream: "Internet"
        case .remoteService: "Website or service"
        }
    }

    public var settingsName: String {
        switch self {
        case .localGateway: "Router / gateway"
        case .ispEdge: "ISP / modem path"
        case .upstream: "Internet check"
        case .remoteService: "Website or service"
        }
    }

    public var helpText: String {
        switch self {
        case .localGateway:
            "Your local router or default gateway. If this fails, the local network is probably the problem."
        case .ispEdge:
            "The next hop after your router, modem, satellite dish, or ISP edge. If this fails while the router works, blame the WAN path."
        case .upstream:
            "A general internet target such as public DNS. If this fails while local/ISP checks work, the broader internet path is suspect."
        case .remoteService:
            "A specific website, API, or service. If this fails while internet checks work, that service is probably isolated."
        }
    }

    public var shortName: String {
        switch self {
        case .localGateway: "Router"
        case .ispEdge: "ISP"
        case .upstream: "Internet"
        case .remoteService: "Service"
        }
    }
}

public struct HostConfig: Identifiable, Codable, Equatable, Sendable {
    public var id: UUID
    public var displayName: String
    public var address: String
    public var tier: NetworkTier? {
        didSet { foreignTierRawValue = nil }
    }
    public var method: PingMethod {
        // Assigning a method this build understands supersedes any foreign
        // value carried over from a newer build (see foreignMethodRawValue).
        didSet { foreignMethodRawValue = nil }
    }
    public var port: UInt16?
    public var interval: Duration
    public var timeout: Duration
    public var thresholds: LatencyThresholds
    public var isEnabled: Bool
    public var notifications: HostNotificationPolicy {
        didSet { foreignNotificationsRawValue = nil }
    }
    public var displayColor: HostDisplayColor?
    /// Raw values exactly as they appeared in the encoded form when a newer
    /// build used an enum case this build does not know. Nil for every host
    /// this build wrote. Preserved so an older build never overwrites a newer
    /// build's stored/synced value with its fallback on the next save. A
    /// fallback method is only a representation; it must not be measured.
    private var foreignMethodRawValue: String?
    private var foreignTierRawValue: String?
    private var foreignNotificationsRawValue: String?

    /// Whether this version recognizes the encoded method. Platform availability
    /// remains governed by the probe factory and build flavor.
    public var hasSupportedMethod: Bool { foreignMethodRawValue == nil }

    var encodedMethodRawValue: String { foreignMethodRawValue ?? method.rawValue }

    public init(
        id: UUID = UUID(),
        displayName: String,
        address: String,
        tier: NetworkTier? = nil,
        method: PingMethod = .tcp,
        port: UInt16? = 443,
        interval: Duration = .seconds(2),
        timeout: Duration = .seconds(2),
        thresholds: LatencyThresholds = .defaults,
        isEnabled: Bool = true,
        notifications: HostNotificationPolicy = .inherit,
        displayColor: HostDisplayColor? = nil
    ) {
        self.id = id
        self.displayName = displayName
        self.address = address
        self.tier = tier
        self.method = method
        self.port = port
        self.interval = interval
        self.timeout = timeout
        self.thresholds = thresholds
        self.isEnabled = isEnabled
        self.notifications = notifications
        self.displayColor = displayColor
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case displayName
        case address
        case tier
        case method
        case port
        case interval
        case timeout
        case thresholds
        case isEnabled
        case notifications
        case displayColor
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        displayName = try container.decode(String.self, forKey: .displayName)
        address = try container.decode(String.self, forKey: .address)
        // Foreign enum values from a newer build are kept verbatim so they
        // survive a re-save/sync. Present malformed tier/method/notifications
        // values are strict and reject the host instead of quietly rewriting
        // them to a default and syncing that back over the original; absent/
        // null non-method keys use the same defaults as `HostConfig.init` for
        // backward-compatible partial payloads (method is always encoded, so
        // its absence means a truncated/corrupt blob). displayColor is the
        // intentional exception: malformed colors decode as nil/automatic.
        let encodedTier = try container.decodeIfPresent(String.self, forKey: .tier)
        if let encodedTier, let knownTier = NetworkTier(rawValue: encodedTier) {
            tier = knownTier
            foreignTierRawValue = nil
        } else {
            tier = nil
            foreignTierRawValue = encodedTier
        }
        // The persisted encoder always writes method, so a missing key means
        // a truncated/corrupt host blob and must throw rather than becoming a
        // normal supported TCP host; an unknown string from a newer build is
        // preserved verbatim.
        let encodedMethod = try container.decode(String.self, forKey: .method)
        if let knownMethod = PingMethod(rawValue: encodedMethod) {
            method = knownMethod
            foreignMethodRawValue = nil
        } else {
            // Retain a known representation without executing a different
            // protocol or rewriting the foreign string to `.tcp` on save.
            method = .tcp
            foreignMethodRawValue = encodedMethod
        }
        port = try container.decodeIfPresent(UInt16.self, forKey: .port)
        interval = try container.decodeIfPresent(Duration.self, forKey: .interval) ?? .seconds(2)
        timeout = try container.decodeIfPresent(Duration.self, forKey: .timeout) ?? .seconds(2)
        thresholds = try container.decodeIfPresent(LatencyThresholds.self, forKey: .thresholds) ?? .defaults
        isEnabled = try container.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true
        let encodedNotifications = try container.decodeIfPresent(String.self, forKey: .notifications)
        if let encodedNotifications, let knownNotifications = HostNotificationPolicy(rawValue: encodedNotifications) {
            notifications = knownNotifications
            foreignNotificationsRawValue = nil
        } else {
            notifications = .inherit
            foreignNotificationsRawValue = encodedNotifications
        }
        displayColor = try? container.decodeIfPresent(HostDisplayColor.self, forKey: .displayColor)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(displayName, forKey: .displayName)
        try container.encode(address, forKey: .address)
        if let foreignTierRawValue {
            try container.encode(foreignTierRawValue, forKey: .tier)
        } else {
            try container.encodeIfPresent(tier, forKey: .tier)
        }
        // Write back a foreign method verbatim: encoding the coerced `.tcp`
        // would overwrite a newer build's real method on the next save/sync.
        try container.encode(encodedMethodRawValue, forKey: .method)
        try container.encodeIfPresent(port, forKey: .port)
        try container.encode(interval, forKey: .interval)
        try container.encode(timeout, forKey: .timeout)
        try container.encode(thresholds, forKey: .thresholds)
        try container.encode(isEnabled, forKey: .isEnabled)
        if let foreignNotificationsRawValue {
            try container.encode(foreignNotificationsRawValue, forKey: .notifications)
        } else {
            try container.encode(notifications, forKey: .notifications)
        }
        try container.encodeIfPresent(displayColor, forKey: .displayColor)
    }

    public static let defaultInternet = HostConfig(displayName: "Cloudflare DNS", address: "1.1.1.1", method: .icmp, port: nil)
    public static let defaultGoogleDNS = HostConfig(displayName: "Google DNS", address: "8.8.8.8", method: .icmp, port: nil)
    public static let fallbackDefaultGatewayAddress = "192.168.1.1"
    public static let defaultGateway = defaultGatewayHost(address: fallbackDefaultGatewayAddress)

    public static func defaultGatewayHost(address: String) -> HostConfig {
        HostConfig(
            displayName: "Default Gateway",
            address: address,
            tier: .localGateway,
            method: .icmp,
            port: nil,
            interval: .seconds(5),
            timeout: .seconds(1),
            thresholds: LatencyThresholds(degradedMilliseconds: 20, downAfterFailures: 3)
        )
    }

    public static func defaultHosts(gatewayAddress: String? = nil) -> [HostConfig] {
        [
            defaultInternet,
            defaultGoogleDNS,
            defaultGatewayHost(address: gatewayAddress ?? fallbackDefaultGatewayAddress)
        ]
    }
    public static let defaultStarlinkDish = HostConfig(
        displayName: "Starlink",
        address: "192.168.100.1",
        tier: .localGateway,
        method: .starlink,
        port: PingMethod.starlink.defaultPort,
        interval: .seconds(5),
        timeout: .seconds(2),
        thresholds: LatencyThresholds(degradedMilliseconds: 150, downAfterFailures: 3)
    )
    public static let starlinkDiscoveryCandidates: [HostConfig] = [
        .defaultStarlinkDish,
        HostConfig(
            displayName: "Starlink",
            address: "192.168.1.1",
            tier: .localGateway,
            method: .starlink,
            port: 9000,
            interval: .seconds(5),
            timeout: .seconds(2),
            thresholds: LatencyThresholds(degradedMilliseconds: 150, downAfterFailures: 3)
        ),
        HostConfig(
            displayName: "Starlink",
            address: "192.168.1.1",
            tier: .localGateway,
            method: .starlink,
            port: PingMethod.starlink.defaultPort,
            interval: .seconds(5),
            timeout: .seconds(2),
            thresholds: LatencyThresholds(degradedMilliseconds: 150, downAfterFailures: 3)
        )
    ]

    /// True when `method` came from a case a newer build uses and is preserved
    /// verbatim; the coerced `.tcp` is only for display/storage, not probing.
    var hasForeignMethod: Bool { !hasSupportedMethod }

    /// False for hosts whose real method this build does not understand: they
    /// stay stored/synced (with their raw method) but must not be probed with
    /// the TCP fallback, which would fabricate latency/failure history and
    /// health for the wrong protocol.
    public var isMeasurementSupported: Bool { hasSupportedMethod }

    /// The raw method identity used when comparing probe configurations and
    /// resetting per-host measurement state (a foreign method differs from
    /// local TCP even though its coerced enum value is `.tcp`).
    public var probeConfigurationMethodKey: String { encodedMethodRawValue }

    /// Raw enum strings preserved from a newer build, if any.
    public var preservedForeignMethodRawValue: String? { foreignMethodRawValue }
    public var preservedForeignTierRawValue: String? { foreignTierRawValue }
    public var preservedForeignNotificationsRawValue: String? { foreignNotificationsRawValue }

    /// Re-attaches preserved foreign raw values after an edit that did not
    /// change the corresponding field (draft round-trip), keeping safe local
    /// fallbacks only as non-persisted runtime values. Passing nil or a known
    /// value for a field leaves it untouched here; drafts construct a fresh
    /// host with fallbacks and call this only for preserved values.
    public func preservingForeignRawValues(
        methodRawValue: String?,
        tierRawValue: String?,
        notificationsRawValue: String?
    ) -> HostConfig {
        var copy = preservingForeignMethodRawValue(methodRawValue)
        if let tierRawValue, NetworkTier(rawValue: tierRawValue) == nil {
            copy.tier = nil
            copy.foreignTierRawValue = tierRawValue
        }
        if let notificationsRawValue, HostNotificationPolicy(rawValue: notificationsRawValue) == nil {
            copy.notifications = .inherit
            copy.foreignNotificationsRawValue = notificationsRawValue
        }
        return copy
    }

    /// Re-attaches a preserved foreign method after an edit that did not
    /// change the method itself (draft round-trip), keeping `.tcp` only as the
    /// local fallback. Passing nil or a known method clears preservation.
    public func preservingForeignMethodRawValue(_ raw: String?) -> HostConfig {
        var copy = self
        guard let raw, PingMethod(rawValue: raw) == nil else {
            copy.foreignMethodRawValue = nil
            return copy
        }
        copy.method = .tcp
        copy.foreignMethodRawValue = raw
        return copy
    }

    public var validationErrors: [HostValidationError] {
        var errors: [HostValidationError] = []
        let trimmedAddress = address.trimmingCharacters(in: .whitespacesAndNewlines)
        if displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            errors.append(.missingDisplayName)
        }
        if trimmedAddress.isEmpty {
            errors.append(.missingAddress)
        } else if trimmedAddress.hasPrefix("-") || trimmedAddress.rangeOfCharacter(from: .controlCharacters) != nil {
            errors.append(.invalidAddress)
        }
        // A host written by a newer build with an unknown method (and maybe no
        // port for it) must stay valid so the next save doesn't drop it and
        // raise a cloud tombstone; its method/port are preserved verbatim.
        if method != .icmp, port == nil, foreignMethodRawValue == nil {
            errors.append(.invalidPort)
        } else if let port, port == 0 {
            errors.append(.invalidPort)
        }
        if interval < .milliseconds(250) {
            errors.append(.intervalTooShort)
        }
        if timeout < .milliseconds(250) {
            errors.append(.timeoutTooShort)
        }
        if thresholds.degradedMilliseconds < 1 {
            errors.append(.degradedThresholdTooLow)
        }
        return errors
    }

    public mutating func apply(method: PingMethod) {
        self.method = method
        self.port = method.defaultPort
    }

    public var requiresLocalNetworkPermission: Bool {
        let normalizedAddress = address.trimmingCharacters(in: .whitespacesAndNewlines)
        let lowercasedAddress = normalizedAddress.lowercased()
        if Self.isLocalIPv6Literal(lowercasedAddress) {
            return true
        }

        let parts = normalizedAddress.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4 else { return false }

        if parts[0] == 10 { return true }
        if parts[0] == 172, (16...31).contains(parts[1]) { return true }
        if parts[0] == 192, parts[1] == 168 { return true }
        if parts[0] == 169, parts[1] == 254 { return true }
        if parts[0] == 127 { return true }
        return false
    }

    public var effectiveNetworkTier: NetworkTier {
        NetworkTierClassifier().tier(for: self)
    }

    /// Probe-affecting fields only. Presentation metadata intentionally does
    /// not participate so a cosmetic edit can update a running session in place.
    public func hasSameProbeConfiguration(as other: HostConfig) -> Bool {
        address == other.address
            && method == other.method
            && foreignMethodRawValue == other.foreignMethodRawValue
            && port == other.port
            && interval == other.interval
            && timeout == other.timeout
            && thresholds == other.thresholds
    }

    public func applyingPresentationMetadata(from other: HostConfig) -> HostConfig {
        var copy = self
        copy.displayName = other.displayName
        // Incoming foreign values take precedence. Otherwise:
        // Assign only when the coerced value really changes: assigning the
        // same fallback would clear a preserved foreign raw value.
        if copy.tier != other.tier || other.foreignTierRawValue != nil {
            copy.tier = other.tier
            copy.foreignTierRawValue = other.foreignTierRawValue
        }
        if copy.notifications != other.notifications || other.foreignNotificationsRawValue != nil {
            copy.notifications = other.notifications
            copy.foreignNotificationsRawValue = other.foreignNotificationsRawValue
        }
        copy.displayColor = other.displayColor?.validatedComponents
        return copy
    }

    public func sanitizedForStorage() -> HostConfig? {
        var host = self
        host.displayName = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        host.address = address.trimmingCharacters(in: .whitespacesAndNewlines)
        host.interval = min(max(interval, .milliseconds(250)), .seconds(86_400))
        host.timeout = min(max(timeout, .milliseconds(250)), .seconds(60))
        // Finite clamp: max(1, +inf) stays inf, which then makes every
        // legacy encode throw after the envelope was already written.
        let finiteDegraded = thresholds.degradedMilliseconds.isFinite
            ? thresholds.degradedMilliseconds
            : LatencyThresholds.defaults.degradedMilliseconds
        host.thresholds.degradedMilliseconds = min(max(1, finiteDegraded), 3_600_000)
        host.thresholds.downAfterFailures = max(1, thresholds.downAfterFailures)
        host.displayColor = displayColor?.validatedComponents
        return host.validationErrors.isEmpty ? host : nil
    }

    public static func sanitizedHosts(_ hosts: [HostConfig], limit: Int = 64) -> [HostConfig] {
        // Duplicate IDs (corrupt or hand-migrated blobs) must not survive: hosts
        // are keyed by ID in coordinators and history, and keyed dictionaries
        // built with uniqueKeysWithValues trap on duplicates.
        var seenIDs = Set<UUID>()
        let uniqueHosts = hosts.compactMap { host -> HostConfig? in
            guard let sanitized = host.sanitizedForStorage(),
                  seenIDs.insert(sanitized.id).inserted else { return nil }
            return sanitized
        }
        return Array(uniqueHosts.prefix(max(1, limit)))
    }

    private static func isLocalIPv6Literal(_ address: String) -> Bool {
        let literal = address.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if literal == "::1" { return true }
        if literal.hasPrefix("fe80:") { return true }
        // Unique-local prefixes only apply to IPv6 literals; a DNS name such
        // as fd.api.example.com never contains a colon.
        if literal.contains(":"), literal.hasPrefix("fc") || literal.hasPrefix("fd") { return true }
        return false
    }
}

public extension HostConfig {
    /// Dedicated identity for the app-managed router entry. This is narrower
    /// than `isDefaultGateway`, which intentionally also classifies other local
    /// gateway-tier hosts for UI and diagnosis.
    var isManagedDefaultGateway: Bool {
        displayName == "Default Gateway"
    }

    /// Stable gateway classification for UI scopes that intentionally omit the router.
    var isDefaultGateway: Bool {
        tier == .localGateway || displayName == "Default Gateway"
    }

    /// True for hosts whose latency stops at the local network: the router
    /// and other private-address hosts, whatever their stored tier. Judged by
    /// address and stored tier, not by name, so a public "API Gateway" host
    /// still counts as internet. Starlink reports the dish's PoP latency, so
    /// it counts as an internet path.
    var measuresOnlyLocalNetwork: Bool {
        method != .starlink
            && (isManagedDefaultGateway || requiresLocalNetworkPermission || tier == .localGateway)
    }

    /// The host to use as primary when none has been chosen, or the chosen one
    /// is gone. Prefers an enabled host past the local router so the menu bar
    /// shows real internet latency rather than the LAN hop; an enabled router
    /// still beats a disabled host, which would never be measured.
    static func preferredPrimary(in hosts: [HostConfig]) -> HostConfig? {
        hosts.first { $0.isEnabled && $0.isMeasurementSupported && !$0.measuresOnlyLocalNetwork }
            ?? hosts.first { $0.isEnabled && $0.isMeasurementSupported }
            ?? hosts.first { $0.isEnabled && !$0.measuresOnlyLocalNetwork }
            ?? hosts.first(where: \.isEnabled)
            ?? hosts.first { $0.isMeasurementSupported && !$0.measuresOnlyLocalNetwork }
            ?? hosts.first(where: \.isMeasurementSupported)
            ?? hosts.first { !$0.measuresOnlyLocalNetwork }
            ?? hosts.first
    }
}

public struct NetworkTierClassifier: Sendable {
    public init() {}

    public func tier(for host: HostConfig) -> NetworkTier {
        if let tier = host.tier {
            return tier
        }
        if host.method == .starlink {
            return .ispEdge
        }
        if host.displayName.localizedCaseInsensitiveContains("gateway") {
            return .localGateway
        }
        if host.requiresLocalNetworkPermission {
            return .localGateway
        }
        if Self.knownUpstreamAddresses.contains(host.address.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) {
            return .upstream
        }
        return .remoteService
    }

    private static let knownUpstreamAddresses: Set<String> = [
        "1.1.1.1",
        "1.0.0.1",
        "8.8.8.8",
        "8.8.4.4",
        "9.9.9.9",
        "149.112.112.112",
        "208.67.222.222",
        "208.67.220.220"
    ]
}

public enum HostValidationError: String, Codable, Equatable, Sendable {
    case missingDisplayName
    case missingAddress
    case invalidAddress
    case invalidPort
    case intervalTooShort
    case timeoutTooShort
    case degradedThresholdTooLow
}

public enum PingMethod: String, CaseIterable, Codable, Sendable {
    case https
    case tcp
    case udp
    case icmp
    case starlink

    public var defaultPort: UInt16? {
        switch self {
        case .https: 443
        case .tcp: 443
        case .udp: 53
        case .icmp: nil
        case .starlink: 9200
        }
    }

    public var displayName: String {
        switch self {
        case .https: "HTTPS"
        case .tcp: "TCP"
        case .udp: "UDP"
        case .icmp: "ICMP"
        case .starlink: "Starlink"
        }
    }

    public static var appStoreAvailableCases: [PingMethod] {
        [.https, .tcp, .udp, .starlink]
    }
}

public struct LatencyThresholds: Codable, Equatable, Sendable {
    public var degradedMilliseconds: Double
    public var downAfterFailures: Int

    public init(degradedMilliseconds: Double = 100, downAfterFailures: Int = 3) {
        self.degradedMilliseconds = degradedMilliseconds
        self.downAfterFailures = max(1, downAfterFailures)
    }

    public static let defaults = LatencyThresholds()
}

public enum HostNotificationPolicy: String, CaseIterable, Codable, Sendable {
    case inherit
    case muted
    case enabled

    public var displayName: String {
        switch self {
        case .inherit: "Use Global Settings"
        case .enabled: "Always Notify"
        case .muted: "Muted"
        }
    }
}

public enum FailureReason: String, Codable, Equatable, Sendable {
    case timeout
    case dnsFailure
    case connectionRefused
    case networkUnavailable
    case cancelled
    case icmpUnavailable
    case starlinkUnavailable
    case unsupportedMethod
    case httpError
    case nonHTTPResponse
    case unknown

    public var userMessage: String {
        switch self {
        case .timeout: "Timed out"
        case .dnsFailure: "DNS failed"
        case .connectionRefused: "Connection refused"
        case .networkUnavailable: "Network unavailable"
        case .cancelled: "Cancelled"
        case .icmpUnavailable: "ICMP unavailable"
        case .starlinkUnavailable: "Starlink unavailable"
        case .unsupportedMethod: "Unsupported method"
        case .httpError: "HTTP error"
        case .nonHTTPResponse: "Non-HTTP response"
        case .unknown: "No response"
        }
    }

    /// CloudKit wire value for compatibility with older builds, whose enum
    /// cannot decode cases added later. Detail for the new cases remains in
    /// the probe metadata note; local JSON/SQLite keep the concrete raw case
    /// and decode unknown future strings as `.unknown`.
    public var wireRawValue: String {
        switch self {
        case .unsupportedMethod, .httpError, .nonHTTPResponse:
            FailureReason.unknown.rawValue
        default:
            rawValue
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let rawValue = try container.decode(String.self)
        // Unknown future wire values degrade to .unknown rather than dropping
        // the enclosing sample.
        self = FailureReason(rawValue: rawValue) ?? .unknown
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

public struct ProbeMetadata: Codable, Equatable, Sendable {
    public var note: String?
    public var starlink: StarlinkTelemetry?

    public init(note: String? = nil, starlink: StarlinkTelemetry? = nil) {
        self.note = note
        self.starlink = starlink
    }
}

public struct StarlinkTelemetry: Codable, Equatable, Sendable {
    public var state: String?
    public var popPingDropRate: Double?
    public var downlinkThroughputBps: Double?
    public var uplinkThroughputBps: Double?
    public var fractionObstructed: Double?
    public var last24hObstructedSeconds: Double?
    public var uptimeSeconds: Double?
    public var hardwareVersion: String?
    public var softwareVersion: String?
    public var countryCode: String?
    public var activeAlerts: [String]

    public init(
        state: String? = nil,
        popPingDropRate: Double? = nil,
        downlinkThroughputBps: Double? = nil,
        uplinkThroughputBps: Double? = nil,
        fractionObstructed: Double? = nil,
        last24hObstructedSeconds: Double? = nil,
        uptimeSeconds: Double? = nil,
        hardwareVersion: String? = nil,
        softwareVersion: String? = nil,
        countryCode: String? = nil,
        activeAlerts: [String] = []
    ) {
        self.state = state.map(Self.truncatedString)
        self.popPingDropRate = popPingDropRate.flatMap(Self.sanitizedRate)
        self.downlinkThroughputBps = downlinkThroughputBps.flatMap(Self.sanitizedNonNegative)
        self.uplinkThroughputBps = uplinkThroughputBps.flatMap(Self.sanitizedNonNegative)
        self.fractionObstructed = fractionObstructed.flatMap(Self.sanitizedRate)
        self.last24hObstructedSeconds = last24hObstructedSeconds.flatMap(Self.sanitizedNonNegative)
        self.uptimeSeconds = uptimeSeconds.flatMap(Self.sanitizedNonNegative)
        self.hardwareVersion = hardwareVersion.map(Self.truncatedString)
        self.softwareVersion = softwareVersion.map(Self.truncatedString)
        self.countryCode = countryCode.map { String($0.prefix(8)) }
        self.activeAlerts = activeAlerts.prefix(32).map(Self.truncatedString)
    }

    // Custom Codable: the synthesized decoder assigns properties directly and
    // would bypass the sanitizing initializer, letting a corrupt or hostile
    // persisted/cloud payload re-arm non-finite values in noteSummary.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            state: try container.decodeIfPresent(String.self, forKey: .state),
            popPingDropRate: try container.decodeIfPresent(Double.self, forKey: .popPingDropRate),
            downlinkThroughputBps: try container.decodeIfPresent(Double.self, forKey: .downlinkThroughputBps),
            uplinkThroughputBps: try container.decodeIfPresent(Double.self, forKey: .uplinkThroughputBps),
            fractionObstructed: try container.decodeIfPresent(Double.self, forKey: .fractionObstructed),
            last24hObstructedSeconds: try container.decodeIfPresent(Double.self, forKey: .last24hObstructedSeconds),
            uptimeSeconds: try container.decodeIfPresent(Double.self, forKey: .uptimeSeconds),
            hardwareVersion: try container.decodeIfPresent(String.self, forKey: .hardwareVersion),
            softwareVersion: try container.decodeIfPresent(String.self, forKey: .softwareVersion),
            countryCode: try container.decodeIfPresent(String.self, forKey: .countryCode),
            activeAlerts: try container.decodeIfPresent([String].self, forKey: .activeAlerts) ?? []
        )
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(state, forKey: .state)
        try container.encodeIfPresent(popPingDropRate, forKey: .popPingDropRate)
        try container.encodeIfPresent(downlinkThroughputBps, forKey: .downlinkThroughputBps)
        try container.encodeIfPresent(uplinkThroughputBps, forKey: .uplinkThroughputBps)
        try container.encodeIfPresent(fractionObstructed, forKey: .fractionObstructed)
        try container.encodeIfPresent(last24hObstructedSeconds, forKey: .last24hObstructedSeconds)
        try container.encodeIfPresent(uptimeSeconds, forKey: .uptimeSeconds)
        try container.encodeIfPresent(hardwareVersion, forKey: .hardwareVersion)
        try container.encodeIfPresent(softwareVersion, forKey: .softwareVersion)
        try container.encodeIfPresent(countryCode, forKey: .countryCode)
        try container.encode(activeAlerts, forKey: .activeAlerts)
    }

    private enum CodingKeys: String, CodingKey {
        case state, popPingDropRate, downlinkThroughputBps, uplinkThroughputBps
        case fractionObstructed, last24hObstructedSeconds, uptimeSeconds
        case hardwareVersion, softwareVersion, countryCode, activeAlerts
    }

    public var noteSummary: String {
        var parts: [String] = []
        if let state, !state.isEmpty {
            parts.append("state=\(state)")
        }
        if let popPingDropRate, let percent = Self.percentText(popPingDropRate) {
            parts.append("drop=\(percent)%")
        }
        if let fractionObstructed, let percent = Self.percentText(fractionObstructed) {
            parts.append("obstructed=\(percent)%")
        }
        if !activeAlerts.isEmpty {
            parts.append("alerts=\(activeAlerts.joined(separator: "|"))")
        }
        return parts.isEmpty ? "Starlink dish status" : parts.joined(separator: " ")
    }

    /// Rates must be finite fractions; anything else (inf/NaN from a hostile
    /// or buggy dish, or a corrupt persisted payload) becomes nil.
    public static func sanitizedRate(_ value: Double) -> Double? {
        guard value.isFinite else { return nil }
        return min(1, max(0, value))
    }

    /// Throughputs/uptimes must be finite and non-negative; absurd magnitudes
    /// are clamped so downstream formatting/persistence stays sane.
    public static func sanitizedNonNegative(_ value: Double) -> Double? {
        guard value.isFinite, value >= 0 else { return nil }
        return min(value, 1e15)
    }

    public static func truncatedString(_ value: String) -> String {
        String(value.prefix(128))
    }

    private static func percentText(_ value: Double) -> Int? {
        guard let sanitized = sanitizedRate(value) else { return nil }
        return Int((sanitized * 100).rounded())
    }
}

public struct SampleLocation: Codable, Equatable, Sendable {
    public var latitude: Double
    public var longitude: Double
    public var horizontalAccuracy: Double?
    public var networkName: String?
    public var networkInterface: String?

    public init?(
        latitude: Double,
        longitude: Double,
        horizontalAccuracy: Double? = nil,
        networkName: String? = nil,
        networkInterface: String? = nil
    ) {
        guard latitude.isFinite,
              longitude.isFinite,
              (-90...90).contains(latitude),
              (-180...180).contains(longitude) else { return nil }

        self.latitude = latitude
        self.longitude = longitude
        if let horizontalAccuracy, horizontalAccuracy.isFinite, horizontalAccuracy >= 0 {
            self.horizontalAccuracy = horizontalAccuracy
        } else {
            self.horizontalAccuracy = nil
        }
        self.networkName = networkName
        self.networkInterface = NetworkInterfaceNormalizer.normalize(networkInterface)
    }

    private enum CodingKeys: String, CodingKey {
        case latitude
        case longitude
        case horizontalAccuracy
        case networkName
        case networkInterface
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let latitude = try container.decode(Double.self, forKey: .latitude)
        let longitude = try container.decode(Double.self, forKey: .longitude)
        let horizontalAccuracy = try container.decodeIfPresent(Double.self, forKey: .horizontalAccuracy)
        let networkName = try container.decodeIfPresent(String.self, forKey: .networkName)
        let networkInterface = try container.decodeIfPresent(String.self, forKey: .networkInterface)

        guard let normalized = SampleLocation(
            latitude: latitude,
            longitude: longitude,
            horizontalAccuracy: horizontalAccuracy,
            networkName: networkName,
            networkInterface: networkInterface
        ) else {
            throw DecodingError.dataCorruptedError(
                forKey: .latitude,
                in: container,
                debugDescription: "Location coordinates must be finite and within valid ranges."
            )
        }
        self = normalized
    }

}

public struct PingResult: Identifiable, Codable, Equatable, Sendable {
    public var id: UUID
    public var hostID: UUID
    public var address: String
    public var method: PingMethod {
        didSet { foreignMethodRawValue = nil }
    }
    public var port: UInt16?
    public var timestamp: Date
    public var latency: Duration?
    public var failureReason: FailureReason? {
        didSet { foreignFailureReasonRawValue = nil }
    }
    public var metadata: ProbeMetadata
    public var location: SampleLocation?
    public var networkInterface: String?
    public var networkName: String?
    public var isVPN: Bool
    /// Raw method/failure-reason strings from a newer build preserved through
    /// storage/export/re-upload; enum properties are safe fallbacks.
    private var foreignMethodRawValue: String?
    private var foreignFailureReasonRawValue: String?

    /// Raw method exactly as sent by the writer; nil for host-local samples
    /// whose method this build understands.
    public var preservedForeignMethodRawValue: String? { foreignMethodRawValue }
    public var methodRawValue: String { foreignMethodRawValue ?? method.rawValue }
    public var preservedForeignFailureReasonRawValue: String? { foreignFailureReasonRawValue }
    public var failureReasonRawValue: String? {
        foreignFailureReasonRawValue ?? failureReason?.rawValue
    }
    /// CloudKit wire value: preserve an unknown peer string verbatim, otherwise
    /// downgrade known newer failure cases to the legacy `unknown` value.
    public var failureReasonWireRawValue: String? {
        if let foreignFailureReasonRawValue { return foreignFailureReasonRawValue }
        return failureReason?.wireRawValue
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case hostID
        case address
        case method
        case port
        case timestamp
        case latency
        case failureReason
        case metadata
        case location
        case networkInterface
        case networkName
        case isVPN
    }

    public init(
        id: UUID = UUID(),
        hostID: UUID,
        address: String = "",
        method: PingMethod = .tcp,
        port: UInt16? = 443,
        timestamp: Date = Date(),
        latency: Duration?,
        failureReason: FailureReason?,
        metadata: ProbeMetadata = ProbeMetadata(),
        location: SampleLocation? = nil,
        networkInterface: String? = nil,
        networkName: String? = nil,
        isVPN: Bool = false,
        preservedForeignMethodRawValue: String? = nil,
        preservedForeignFailureReasonRawValue: String? = nil
    ) {
        self.id = id
        self.hostID = hostID
        self.address = address
        self.method = method
        self.foreignMethodRawValue = preservedForeignMethodRawValue.flatMap {
            PingMethod(rawValue: $0) == nil ? $0 : nil
        }
        self.port = port
        self.timestamp = timestamp
        self.latency = latency
        self.failureReason = failureReason
        self.foreignFailureReasonRawValue = preservedForeignFailureReasonRawValue.flatMap {
            FailureReason(rawValue: $0) == nil ? $0 : nil
        }
        self.metadata = metadata
        self.location = location
        self.networkInterface = NetworkInterfaceNormalizer.normalize(networkInterface)
        self.networkName = networkName
        self.isVPN = isVPN
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        hostID = try container.decode(UUID.self, forKey: .hostID)
        address = try container.decode(String.self, forKey: .address)
        // Unknown raw enum strings use safe fallbacks instead of rejecting the
        // sample: a newer build's unknown failure reason stays a failure
        // (`.unknown`), an unknown method coerces to `.tcp` only for local
        // measurement/labeling. Malformed non-string values still throw.
        // The encoder always writes method; a missing key means a truncated
        // sample (matches HostConfig's strict method key). Unknown string
        // values from a newer build still coerce to `.tcp` for local display.
        let encodedMethod = try container.decode(String.self, forKey: .method)
        if let knownMethod = PingMethod(rawValue: encodedMethod) {
            method = knownMethod
            foreignMethodRawValue = nil
        } else {
            method = .tcp
            foreignMethodRawValue = encodedMethod
        }
        port = try container.decodeIfPresent(UInt16.self, forKey: .port)
        timestamp = try container.decode(Date.self, forKey: .timestamp)
        latency = try container.decodeIfPresent(Duration.self, forKey: .latency)
        let encodedFailureReason = try container.decodeIfPresent(String.self, forKey: .failureReason)
        if let encodedFailureReason {
            if let knownReason = FailureReason(rawValue: encodedFailureReason) {
                failureReason = knownReason
                foreignFailureReasonRawValue = nil
            } else {
                failureReason = .unknown
                foreignFailureReasonRawValue = encodedFailureReason
            }
        } else {
            failureReason = nil
            foreignFailureReasonRawValue = nil
        }
        // Metadata stays lenient: a corrupt note blob should not discard an
        // otherwise valid sample.
        metadata = (try? container.decodeIfPresent(ProbeMetadata.self, forKey: .metadata)) ?? nil ?? ProbeMetadata()
        location = (try? container.decodeIfPresent(SampleLocation.self, forKey: .location)) ?? nil
        networkInterface = NetworkInterfaceNormalizer.normalize(
            try container.decodeIfPresent(String.self, forKey: .networkInterface)
        )
        networkName = try container.decodeIfPresent(String.self, forKey: .networkName)
        isVPN = try container.decodeIfPresent(Bool.self, forKey: .isVPN) ?? false
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(hostID, forKey: .hostID)
        try container.encode(address, forKey: .address)
        try container.encode(methodRawValue, forKey: .method)
        try container.encodeIfPresent(port, forKey: .port)
        try container.encode(timestamp, forKey: .timestamp)
        try container.encodeIfPresent(latency, forKey: .latency)
        try container.encodeIfPresent(failureReasonRawValue, forKey: .failureReason)
        try container.encode(metadata, forKey: .metadata)
        try container.encodeIfPresent(location, forKey: .location)
        try container.encodeIfPresent(networkInterface, forKey: .networkInterface)
        try container.encodeIfPresent(networkName, forKey: .networkName)
        try container.encode(isVPN, forKey: .isVPN)
    }

    public var isSuccess: Bool {
        latency != nil && failureReason == nil
    }

    /// True when the result reflects lost network connectivity rather than a
    /// reachable host answering with an HTTP/non-HTTP application-level error
    /// (a response proved the network path works even if the status/format is
    /// not success).
    public var isConnectivityFailure: Bool {
        !isSuccess && failureReason != .httpError && failureReason != .nonHTTPResponse
    }

    public static func success(
        hostID: UUID,
        latency: Duration,
        timestamp: Date = Date(),
        metadata: ProbeMetadata = ProbeMetadata(),
        location: SampleLocation? = nil,
        networkInterface: String? = nil,
        networkName: String? = nil,
        isVPN: Bool = false
    ) -> PingResult {
        PingResult(
            hostID: hostID,
            timestamp: timestamp,
            latency: latency,
            failureReason: nil,
            metadata: metadata,
            location: location,
            networkInterface: networkInterface,
            networkName: networkName,
            isVPN: isVPN
        )
    }

    public static func failure(
        hostID: UUID,
        reason: FailureReason,
        timestamp: Date = Date(),
        metadata: ProbeMetadata = ProbeMetadata(),
        location: SampleLocation? = nil,
        networkInterface: String? = nil,
        networkName: String? = nil,
        isVPN: Bool = false
    ) -> PingResult {
        PingResult(
            hostID: hostID,
            timestamp: timestamp,
            latency: nil,
            failureReason: reason,
            metadata: metadata,
            location: location,
            networkInterface: networkInterface,
            networkName: networkName,
            isVPN: isVPN
        )
    }

    public func withHostMetadata(from host: HostConfig) -> PingResult {
        var copy = self
        copy.hostID = host.id
        copy.address = host.address
        copy.method = host.method
        copy.foreignMethodRawValue = host.preservedForeignMethodRawValue
        copy.port = host.port
        return copy
    }
}

public enum HealthStatus: String, Codable, Equatable, Sendable {
    case noData
    case healthy
    case degraded
    case down
}

public enum NetworkConnectivityStatus: String, CaseIterable, Codable, Equatable, Sendable {
    case connected
    case noInternet
    case noIPAddress
    case notConnected

    public static let defaultAlertStatuses: Set<NetworkConnectivityStatus> = [.noInternet]

    /// Shared NWPath classification: both the macOS and iOS apps map path
    /// status through here so they can never drift apart (previously each
    /// app kept its own copy of the same switch).
    public init(path: NWPath) {
        switch path.status {
        case .satisfied: self = .connected
        case .requiresConnection: self = .noInternet
        case .unsatisfied: self = path.availableInterfaces.isEmpty ? .notConnected : .noIPAddress
        @unknown default: self = .notConnected
        }
    }

    public var displayName: String {
        switch self {
        case .connected: "Connected"
        case .noInternet: "No Internet"
        case .noIPAddress: "No IP Address"
        case .notConnected: "Not Connected"
        }
    }

    public var defaultColorHex: String {
        switch self {
        case .connected: "#7DC45B"
        case .noInternet: "#F08A3C"
        case .noIPAddress: "#FFD24A"
        case .notConnected: "#F05B5F"
        }
    }
}

public enum DiagnosisAlertSensitivity: String, CaseIterable, Codable, Equatable, Sendable {
    case conservative
    case balanced
    case sensitive

    public var displayName: String {
        switch self {
        case .conservative: "Conservative"
        case .balanced: "Balanced"
        case .sensitive: "Sensitive"
        }
    }
}

public struct HostHealth: Codable, Equatable, Sendable {
    public var hostID: UUID
    public var latestResult: PingResult?
    public var consecutiveFailureCount: Int
    public var status: HealthStatus
    public var lastRecoveryTransition: Date?
    public var lastFailureTransition: Date?
    public var thresholds: LatencyThresholds

    public init(hostID: UUID, thresholds: LatencyThresholds = .defaults) {
        self.hostID = hostID
        self.latestResult = nil
        self.consecutiveFailureCount = 0
        self.status = .noData
        self.lastRecoveryTransition = nil
        self.lastFailureTransition = nil
        self.thresholds = thresholds
    }

    public mutating func ingest(_ result: PingResult) {
        let previous = status
        latestResult = result

        if let latency = result.latency {
            consecutiveFailureCount = 0
            let milliseconds = latency.milliseconds
            status = milliseconds >= thresholds.degradedMilliseconds ? .degraded : .healthy
        } else {
            consecutiveFailureCount += 1
            status = consecutiveFailureCount >= thresholds.downAfterFailures ? .down : .degraded
        }

        if previous == .down, status == .healthy || status == .degraded {
            lastRecoveryTransition = result.timestamp
        }
        if previous != .down, status == .down {
            lastFailureTransition = result.timestamp
        }
    }
}

public struct SampleSeries: Codable, Equatable, Sendable {
    public var hostID: UUID
    private var buffer: BoundedBuffer<PingResult>

    public var capacity: Int {
        get { buffer.capacity }
        set {
            buffer.setCapacity(min(
                max(1, newValue),
                BoundedBuffer<PingResult>.maximumDecodedCapacity
            ))
        }
    }

    public var samples: [PingResult] {
        buffer.elements
    }

    public init(hostID: UUID, capacity: Int = 300) {
        self.hostID = hostID
        self.buffer = BoundedBuffer(capacity: min(
            max(1, capacity),
            BoundedBuffer<PingResult>.maximumDecodedCapacity
        ))
    }

    public mutating func append(_ result: PingResult) {
        buffer.append(result)
    }

    public func samples(since cutoff: Date) -> [PingResult] {
        buffer.elements.filter { $0.timestamp >= cutoff }
    }

    public func recentSamples(limit: Int) -> [PingResult] {
        buffer.suffix(limit)
    }

    public var stats: SampleStats {
        SampleStats(samples: samples)
    }

    private enum CodingKeys: String, CodingKey {
        case hostID
        case capacity
        case samples
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        hostID = try container.decode(UUID.self, forKey: .hostID)
        let decodedCapacity = try container.decode(Int.self, forKey: .capacity)
        let decodedSamples = try container.decode([PingResult].self, forKey: .samples)
        let capacity = min(
            max(1, decodedCapacity),
            BoundedBuffer<PingResult>.maximumDecodedCapacity
        )
        buffer = BoundedBuffer(elements: decodedSamples, capacity: capacity)
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(hostID, forKey: .hostID)
        try container.encode(capacity, forKey: .capacity)
        try container.encode(samples, forKey: .samples)
    }

    public static func == (lhs: SampleSeries, rhs: SampleSeries) -> Bool {
        lhs.hostID == rhs.hostID
            && lhs.buffer == rhs.buffer
    }
}

public struct SampleStats: Equatable, Sendable {
    public let transmitted: Int
    public let received: Int
    public let lossPercent: Double
    public let minimumMilliseconds: Double?
    public let averageMilliseconds: Double?
    public let maximumMilliseconds: Double?

    public init(samples: [PingResult]) {
        transmitted = samples.count
        var receivedCount = 0
        var latencyTotal = 0.0
        var minimum: Double?
        var maximum: Double?
        var lossFraction = 0.0

        for sample in samples {
            if let latency = sample.latency?.milliseconds {
                receivedCount += 1
                latencyTotal += latency
                minimum = minimum.map { Swift.min($0, latency) } ?? latency
                maximum = maximum.map { Swift.max($0, latency) } ?? latency
            }
            if let starlinkDropRate = sample.metadata.starlink?.popPingDropRate {
                lossFraction += min(1, max(0, starlinkDropRate))
            } else {
                lossFraction += sample.isSuccess ? 0 : 1
            }
        }

        received = receivedCount
        lossPercent = transmitted == 0 ? 0 : (lossFraction / Double(transmitted)) * 100
        minimumMilliseconds = minimum
        maximumMilliseconds = maximum
        averageMilliseconds = receivedCount == 0 ? nil : latencyTotal / Double(receivedCount)
    }
}
