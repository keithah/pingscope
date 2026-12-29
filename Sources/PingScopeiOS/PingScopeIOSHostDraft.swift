import Foundation
import PingScopeCore

public struct PingScopeIOSHostDraft: Equatable, Sendable {
    public var id: UUID
    public var displayName: String
    public var address: String
    public var tier: NetworkTier? {
        didSet {
            if tier != oldValue { preservedForeignTierRawValue = nil }
        }
    }
    public var method: PingMethod {
        didSet {
            if method != oldValue { preservedForeignMethodRawValue = nil }
        }
    }
    public var portText: String
    public var intervalMilliseconds: Double
    public var timeoutMilliseconds: Double
    public var degradedMilliseconds: Double
    public var downAfterFailures: Int
    public var isEnabled: Bool
    public var notifications: HostNotificationPolicy {
        didSet {
            if notifications != oldValue { preservedForeignNotificationsRawValue = nil }
        }
    }
    public var displayColor: HostDisplayColor?
    private(set) var preservedForeignMethodRawValue: String?
    private var preservedForeignTierRawValue: String?
    private var preservedForeignNotificationsRawValue: String?

    public init(host: HostConfig) {
        self.id = host.id
        self.displayName = host.displayName
        self.address = host.address
        self.tier = host.tier
        self.method = host.method
        self.portText = host.port.map(String.init) ?? ""
        self.intervalMilliseconds = host.interval.seconds * 1_000
        self.timeoutMilliseconds = host.timeout.seconds * 1_000
        self.degradedMilliseconds = host.thresholds.degradedMilliseconds
        self.downAfterFailures = host.thresholds.downAfterFailures
        self.isEnabled = host.isEnabled
        self.notifications = host.notifications
        self.displayColor = host.displayColor?.validatedComponents
        self.preservedForeignMethodRawValue = host.preservedForeignMethodRawValue
        self.preservedForeignTierRawValue = host.preservedForeignTierRawValue
        self.preservedForeignNotificationsRawValue = host.preservedForeignNotificationsRawValue
    }

    public var finalizedHost: HostConfig {
        let host = HostConfig(
            id: id,
            displayName: displayName.trimmingCharacters(in: .whitespacesAndNewlines),
            address: address.trimmingCharacters(in: .whitespacesAndNewlines),
            tier: tier,
            method: method,
            port: UInt16(portText),
            interval: .milliseconds(intervalMilliseconds),
            timeout: .milliseconds(timeoutMilliseconds),
            thresholds: LatencyThresholds(
                degradedMilliseconds: degradedMilliseconds,
                downAfterFailures: downAfterFailures
            ),
            isEnabled: isEnabled,
            notifications: notifications,
            displayColor: displayColor?.validatedComponents
        )
        return host.preservingForeignRawValues(
            methodRawValue: preservedForeignMethodRawValue,
            tierRawValue: preservedForeignTierRawValue,
            notificationsRawValue: preservedForeignNotificationsRawValue
        )
    }

    public var validationErrors: [HostValidationError] {
        let host = finalizedHost
        var errors = host.validationErrors
        if !host.hasSupportedMethod, !portText.isEmpty, host.port == nil {
            errors.append(.invalidPort)
        }
        return errors
    }

    public var canSave: Bool {
        validationErrors.isEmpty
    }

    public var usesAutomaticDisplayColor: Bool {
        displayColor == nil
    }

    public mutating func apply(method: PingMethod) {
        preservedForeignMethodRawValue = nil
        self.method = method
        self.portText = method.defaultPort.map(String.init) ?? ""
    }

    /// Explicit picker selection: choosing None clears any retained foreign
    /// tier instead of treating the identical fallback assignment as a no-op.
    public mutating func apply(tier: NetworkTier?) {
        preservedForeignTierRawValue = nil
        self.tier = tier
    }

    /// Explicit picker selection: choosing Inherit clears any retained
    /// foreign notification policy.
    public mutating func apply(notifications: HostNotificationPolicy) {
        preservedForeignNotificationsRawValue = nil
        self.notifications = notifications
    }
}
