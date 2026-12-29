import Foundation

public enum NotificationAlertStyle: String, CaseIterable, Codable, Equatable, Sendable {
    case quiet
    case balanced
    case verbose
    case custom

    public static let presetCases: [NotificationAlertStyle] = [.quiet, .balanced, .verbose]

    public var displayName: String {
        switch self {
        case .quiet: "Quiet"
        case .balanced: "Balanced"
        case .verbose: "Verbose"
        case .custom: "Custom"
        }
    }

    public var detail: String {
        switch self {
        case .quiet:
            "Only outage and recovery alerts."
        case .balanced:
            "Recommended alerts without noisy transient changes."
        case .verbose:
            "All alert categories with faster sensitivity."
        case .custom:
            "Manual alert and threshold settings."
        }
    }
}

public struct NotificationRuleSet: Codable, Equatable, Sendable {
    public var isEnabled: Bool
    /// Lower-clamped on every assignment: a negative cooldown makes
    /// `shouldSend` permanently true (alert flood). The ceiling is applied
    /// at init/decode and edit commit — clamping it here on every assignment would
    /// rewrite the settings text field mid-typing.
    public var cooldown: Duration {
        didSet { cooldown = max(cooldown, .zero) }
    }
    public var alertTypes: Set<AlertType>
    /// Lower-clamped on every assignment: a zero/negative threshold makes
    /// every successful sample count as high-latency. Ceiling at init/decode/commit.
    public var latencyThreshold: Duration {
        didSet { latencyThreshold = max(latencyThreshold, .milliseconds(1)) }
    }
    public var highLatencyConsecutiveSamples: Int
    public var internetLossFailureRatio: Double
    public var diagnosisSensitivity: DiagnosisAlertSensitivity
    public var pathDegradedConsecutiveSamples: Int
    public var notifyOnRecovery: Bool

    public init(
        isEnabled: Bool = true,
        cooldown: Duration = .seconds(300),
        alertTypes: Set<AlertType> = [
            .hostDown,
            .recovered,
            .highLatency,
            .internetLoss,
            .localNetworkDown,
            .ispPathDown,
            .upstreamDown,
            .remoteServiceDown
        ],
        latencyThreshold: Duration = .milliseconds(250),
        highLatencyConsecutiveSamples: Int = 5,
        internetLossFailureRatio: Double = 1.0,
        diagnosisSensitivity: DiagnosisAlertSensitivity = .balanced,
        pathDegradedConsecutiveSamples: Int = 3,
        notifyOnRecovery: Bool = true
    ) {
        self.isEnabled = isEnabled
        self.cooldown = Self.clampedCooldown(cooldown)
        self.alertTypes = alertTypes
        self.latencyThreshold = Self.clampedLatencyThreshold(latencyThreshold)
        self.highLatencyConsecutiveSamples = max(1, highLatencyConsecutiveSamples)
        self.internetLossFailureRatio = Self.clampedRatio(internetLossFailureRatio)
        self.diagnosisSensitivity = diagnosisSensitivity
        self.pathDegradedConsecutiveSamples = max(1, pathDegradedConsecutiveSamples)
        self.notifyOnRecovery = notifyOnRecovery
    }

    public init(style: NotificationAlertStyle) {
        self = Self.rules(for: style)
    }

    /// Commits a completed cooldown edit. Draft assignments remain independent
    /// of the persistence bounds so text entry is not rewritten mid-edit.
    public mutating func commitCooldown(_ value: Duration) {
        cooldown = Self.clampedCooldown(value)
    }

    /// Commits a completed latency-threshold edit.
    public mutating func commitLatencyThreshold(_ value: Duration) {
        latencyThreshold = Self.clampedLatencyThreshold(value)
    }

    public var alertStyle: NotificationAlertStyle {
        for style in [NotificationAlertStyle.quiet, .balanced, .verbose] {
            if matchesPreset(style) {
                return style
            }
        }
        return .custom
    }

    public mutating func apply(style: NotificationAlertStyle) {
        guard style != .custom else { return }
        let wasEnabled = isEnabled
        self = Self.rules(for: style)
        isEnabled = wasEnabled
    }

    public static func rules(for style: NotificationAlertStyle) -> NotificationRuleSet {
        switch style {
        case .quiet:
            NotificationRuleSet(
                alertTypes: [
                    .hostDown,
                    .recovered,
                    .internetLoss,
                    .localNetworkDown,
                    .ispPathDown,
                    .upstreamDown,
                    .remoteServiceDown
                ],
                latencyThreshold: .milliseconds(250),
                highLatencyConsecutiveSamples: 10,
                internetLossFailureRatio: 1.0,
                diagnosisSensitivity: .conservative,
                pathDegradedConsecutiveSamples: 5,
                notifyOnRecovery: true
            )
        case .balanced, .custom:
            NotificationRuleSet()
        case .verbose:
            NotificationRuleSet(
                alertTypes: Set(AlertType.allCases),
                latencyThreshold: .milliseconds(250),
                highLatencyConsecutiveSamples: 3,
                internetLossFailureRatio: 0.75,
                diagnosisSensitivity: .sensitive,
                pathDegradedConsecutiveSamples: 2,
                notifyOnRecovery: true
            )
        }
    }

    private func matchesPreset(_ style: NotificationAlertStyle) -> Bool {
        let preset = Self.rules(for: style)
        return cooldown == preset.cooldown
            && alertTypes == preset.alertTypes
            && latencyThreshold == preset.latencyThreshold
            && highLatencyConsecutiveSamples == preset.highLatencyConsecutiveSamples
            && internetLossFailureRatio == preset.internetLossFailureRatio
            && diagnosisSensitivity == preset.diagnosisSensitivity
            && pathDegradedConsecutiveSamples == preset.pathDegradedConsecutiveSamples
            && notifyOnRecovery == preset.notifyOnRecovery
    }

    private enum CodingKeys: String, CodingKey {
        case isEnabled
        case cooldown
        case alertTypes
        case latencyThreshold
        case highLatencyConsecutiveSamples
        case internetLossFailureRatio
        case diagnosisSensitivity
        case pathDegradedConsecutiveSamples
        case notifyOnRecovery
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.isEnabled = try container.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true
        self.cooldown = Self.clampedCooldown(try container.decodeIfPresent(Duration.self, forKey: .cooldown) ?? .seconds(300))
        self.alertTypes = try container.decodeIfPresent(Set<AlertType>.self, forKey: .alertTypes) ?? NotificationRuleSet().alertTypes
        self.latencyThreshold = Self.clampedLatencyThreshold(try container.decodeIfPresent(Duration.self, forKey: .latencyThreshold) ?? .milliseconds(250))
        self.highLatencyConsecutiveSamples = max(1, try container.decodeIfPresent(Int.self, forKey: .highLatencyConsecutiveSamples) ?? 5)
        self.internetLossFailureRatio = Self.clampedRatio(try container.decodeIfPresent(Double.self, forKey: .internetLossFailureRatio) ?? 1.0)
        self.diagnosisSensitivity = try container.decodeIfPresent(DiagnosisAlertSensitivity.self, forKey: .diagnosisSensitivity) ?? .balanced
        self.pathDegradedConsecutiveSamples = max(1, try container.decodeIfPresent(Int.self, forKey: .pathDegradedConsecutiveSamples) ?? 3)
        self.notifyOnRecovery = try container.decodeIfPresent(Bool.self, forKey: .notifyOnRecovery) ?? true
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(isEnabled, forKey: .isEnabled)
        try container.encode(cooldown, forKey: .cooldown)
        try container.encode(alertTypes, forKey: .alertTypes)
        try container.encode(latencyThreshold, forKey: .latencyThreshold)
        try container.encode(highLatencyConsecutiveSamples, forKey: .highLatencyConsecutiveSamples)
        try container.encode(internetLossFailureRatio, forKey: .internetLossFailureRatio)
        try container.encode(diagnosisSensitivity, forKey: .diagnosisSensitivity)
        try container.encode(pathDegradedConsecutiveSamples, forKey: .pathDegradedConsecutiveSamples)
        try container.encode(notifyOnRecovery, forKey: .notifyOnRecovery)
    }

    private static func clampedRatio(_ ratio: Double) -> Double {
        guard ratio.isFinite else { return 1.0 }
        return min(max(ratio, 0.1), 1.0)
    }

    static func clampedCooldown(_ cooldown: Duration) -> Duration {
        min(max(cooldown, .zero), .seconds(86_400))
    }

    static func clampedLatencyThreshold(_ threshold: Duration) -> Duration {
        min(max(threshold, .milliseconds(1)), .milliseconds(3_600_000))
    }
}

public enum AlertType: String, CaseIterable, Codable, Hashable, Sendable {
    case hostDown
    case recovered
    case highLatency
    case networkChange
    case internetLoss
    case localNetworkDown
    case ispPathDown
    case upstreamDown
    case remoteServiceDown
    case pathDegraded
}

public enum AlertDecision: Equatable, Sendable {
    case hostDown(hostID: UUID)
    case recovered(hostID: UUID)
    case highLatency(hostID: UUID)
    case networkChange(previousGateway: String?, currentGateway: String?)
    case internetLoss
    case networkStatus(NetworkConnectivityStatus)
    case localNetworkDown
    case ispPathDown
    case upstreamDown
    case remoteServiceDown(hostIDs: [UUID])
    case pathDegraded(tier: NetworkTier)
    case pathRecovered

    /// Safe for diagnostics, including decisions that carry gateway addresses.
    public var logCategory: String {
        switch self {
        case .hostDown: "hostDown"
        case .recovered: "recovered"
        case .internetLoss: "internetLoss"
        case .localNetworkDown: "localNetworkDown"
        case .ispPathDown: "ispPathDown"
        case .upstreamDown: "upstreamDown"
        case .remoteServiceDown: "remoteServiceDown"
        case .pathDegraded: "pathDegraded"
        case .pathRecovered: "pathRecovered"
        case .highLatency: "highLatency"
        case .networkChange: "networkChange"
        case .networkStatus: "networkStatus"
        }
    }
}

/// Cooldowns are enforced with monotonic elapsed time using the injected
/// clock; the `date` parameters and sample timestamps on the public evaluate
/// APIs identify when the event occurred for display/history and do not
/// control cooldown expiry (so wall-clock corrections cannot bypass or extend
/// a cooldown).
public struct AlertDecisionEngine: Sendable {
    /// A diagnosis alert the engine is willing to emit but has not yet committed.
    ///
    /// ``diagnosisAlertCandidate(_:at:)`` performs all streak bookkeeping and
    /// gating but leaves the cooldown and last-alerted signature untouched; the
    /// caller commits via ``commit(_:)`` only once it has decided to actually
    /// deliver the alert. Otherwise a suppressed candidate would consume the
    /// cooldown budget of a later, real one.
    public struct DiagnosisAlertCandidate: Equatable, Sendable {
        public let decision: AlertDecision
        fileprivate let type: AlertType
        fileprivate let signature: String
    }

    /// Host-scoped alert types (down / recovered / high latency) cool down per
    /// host; everything else is a single network-wide event. Without the host
    /// dimension, host A's edge-triggered `hostDown` would consume the cooldown
    /// and permanently swallow host B's transition inside the same window.
    private struct CooldownKey: Hashable, Sendable {
        let type: AlertType
        let hostID: UUID?
    }

    private struct HighLatencyStreak: Sendable {
        let id = UUID()
        var count = 0
    }

    public var rules: NotificationRuleSet
    private let monotonicNow: @Sendable () -> ContinuousClock.Instant
    private var lastSentMonotonicAt: [CooldownKey: ContinuousClock.Instant] = [:]
    private var lastDiagnosisSignature: String?
    private var lastAlertedDiagnosisSignature: String?
    private var diagnosisStreakSignature: String?
    private var diagnosisStreakCount = 0
    private var highLatencyStreaks: [UUID: HighLatencyStreak] = [:]

    public init(
        rules: NotificationRuleSet = NotificationRuleSet(),
        monotonicNow: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now }
    ) {
        self.rules = rules
        self.monotonicNow = monotonicNow
    }

    public mutating func prune(activeHostIDs: Set<UUID>) {
        lastSentMonotonicAt = lastSentMonotonicAt.filter { key, _ in
            key.hostID.map(activeHostIDs.contains) ?? true
        }
        highLatencyStreaks = highLatencyStreaks.filter { hostID, _ in
            activeHostIDs.contains(hostID)
        }
    }

    /// Clears cooldown, diagnosis-streak, and high-latency streak state
    /// while preserving the configured rules. Used by an explicit runtime
    /// reset so stale suppression cannot hide alerts for the fresh session.
    public mutating func resetState() {
        lastSentMonotonicAt = [:]
        lastDiagnosisSignature = nil
        lastAlertedDiagnosisSignature = nil
        diagnosisStreakSignature = nil
        diagnosisStreakCount = 0
        highLatencyStreaks = [:]
    }

    /// A per-host transition alert that passed every gate except delivery.
    /// Produced by ``transitionAlertCandidate(result:previousStatus:currentStatus:)``,
    /// which performs the streak bookkeeping without touching cooldown state;
    /// ``commit(_:)-swift.method`` records the cooldown once the caller decides
    /// the alert will actually be delivered.
    public struct TransitionAlertCandidate: Equatable, Sendable {
        public let decision: AlertDecision
        public let type: AlertType
        public let hostID: UUID
        public let date: Date
        /// Distinguishes qualifying streaks while an earlier delivery is pending.
        public let highLatencyStreakID: UUID?
        fileprivate let highLatencySampleCount: Int
    }

    /// Evaluates and immediately commits. Use
    /// ``transitionAlertCandidate(result:previousStatus:currentStatus:)`` +
    /// ``commit(_:)-swift.method`` instead when the caller may still suppress
    /// the alert.
    public mutating func evaluate(
        result: PingResult,
        previousStatus: HealthStatus,
        currentStatus: HealthStatus
    ) -> AlertDecision? {
        guard let candidate = transitionAlertCandidate(
            result: result,
            previousStatus: previousStatus,
            currentStatus: currentStatus
        ) else { return nil }
        commit(candidate)
        return candidate.decision
    }

    /// Runs the edge-detection and high-latency streak bookkeeping for this
    /// result and returns the alert the engine would emit, without committing
    /// cooldown state.
    public mutating func transitionAlertCandidate(
        result: PingResult,
        previousStatus: HealthStatus,
        currentStatus: HealthStatus
    ) -> TransitionAlertCandidate? {
        guard rules.isEnabled else { return nil }

        let candidate: (AlertType, AlertDecision)?
        let isHighLatency = result.latency.map { $0 >= rules.latencyThreshold } ?? false
        if isHighLatency {
            highLatencyStreaks[result.hostID, default: HighLatencyStreak()].count += 1
        } else {
            highLatencyStreaks[result.hostID] = nil
        }

        if currentStatus == .down, previousStatus != .down {
            candidate = (.hostDown, .hostDown(hostID: result.hostID))
        } else if previousStatus == .down, currentStatus != .down, rules.notifyOnRecovery {
            candidate = (.recovered, .recovered(hostID: result.hostID))
        } else if isHighLatency, highLatencyStreaks[result.hostID, default: HighLatencyStreak()].count >= rules.highLatencyConsecutiveSamples {
            candidate = (.highLatency, .highLatency(hostID: result.hostID))
        } else {
            candidate = nil
        }

        guard let (type, decision) = candidate, rules.alertTypes.contains(type) else {
            return nil
        }
        guard shouldSend(type, hostID: result.hostID) else {
            return nil
        }
        return TransitionAlertCandidate(
            decision: decision,
            type: type,
            hostID: result.hostID,
            date: result.timestamp,
            highLatencyStreakID: highLatencyStreaks[result.hostID]?.id,
            highLatencySampleCount: highLatencyStreaks[result.hostID]?.count ?? 0
        )
    }

    /// Re-checks the cooldown gate for a previously captured transition
    /// candidate. Callers that awaited before scheduling must revalidate so a
    /// newer delivered alert cannot be duplicated inside its cooldown window.
    public func canDeliver(_ candidate: TransitionAlertCandidate) -> Bool {
        shouldSend(candidate.type, hostID: candidate.hostID)
    }

    /// Records that `candidate` was actually delivered, starting its per-host
    /// cooldown. An undelivered candidate must never be committed: burning the
    /// cooldown for a suppressed alert silently swallows the next real one
    /// inside the window.
    public mutating func commit(_ candidate: TransitionAlertCandidate) {
        let key = CooldownKey(type: candidate.type, hostID: candidate.hostID)
        // Start cooldown at delivery, independent of sample timestamps and
        // the order in which concurrent deliveries complete.
        lastSentMonotonicAt[key] = monotonicNow()
        if candidate.type == .highLatency,
           var streak = highLatencyStreaks[candidate.hostID],
           streak.id == candidate.highLatencyStreakID {
            // Delivery may suspend while more samples arrive. Consume only
            // the prefix that produced this candidate; a healthy sample may
            // also have started an entirely new streak in the meantime.
            streak.count = max(0, streak.count - candidate.highLatencySampleCount)
            highLatencyStreaks[candidate.hostID] = streak.count > 0 ? streak : nil
        }
    }

    /// Retain the date label for source compatibility. Cooldowns use
    /// monotonic time so clock changes cannot extend or bypass them.
    public func networkChangeCandidate(
        previousGateway: String?,
        currentGateway: String?,
        at _: Date = Date()
    ) -> AlertDecision? {
        guard rules.isEnabled,
              rules.alertTypes.contains(.networkChange),
              let previousGateway,
              let currentGateway,
              previousGateway != currentGateway
        else {
            return nil
        }
        guard shouldSend(.networkChange) else { return nil }
        return .networkChange(previousGateway: previousGateway, currentGateway: currentGateway)
    }

    public mutating func commitNetworkChange() {
        lastSentMonotonicAt[CooldownKey(type: .networkChange, hostID: nil)] = monotonicNow()
    }

    public mutating func evaluateNetworkChange(
        previousGateway: String?,
        currentGateway: String?,
        at date: Date = Date()
    ) -> AlertDecision? {
        guard let decision = networkChangeCandidate(
            previousGateway: previousGateway, currentGateway: currentGateway, at: date
        ) else { return nil }
        commitNetworkChange()
        return decision
    }

    /// Returns an internet-loss alert decision without committing its
    /// cooldown, so async callers can commit only after delivery succeeds.
    /// Retain the date label for source compatibility. Cooldowns use
    /// monotonic time so clock changes cannot extend or bypass them.
    public func internetLossCandidate(
        results: [PingResult],
        at _: Date = Date()
    ) -> AlertDecision? {
        guard rules.isEnabled,
              rules.alertTypes.contains(.internetLoss),
              !results.isEmpty
        else {
            return nil
        }
        let failedCount = results.reduce(0) { count, result in
            count + (result.isConnectivityFailure ? 1 : 0)
        }
        let failureRatio = Double(failedCount) / Double(results.count)
        guard failureRatio >= rules.internetLossFailureRatio else { return nil }
        guard shouldSend(.internetLoss) else { return nil }
        return .internetLoss
    }

    /// Keep the date argument for source compatibility. Cooldown begins
    /// at delivery on the monotonic clock, independent of sample dates.
    public mutating func commitInternetLoss(at _: Date = Date()) {
        let key = CooldownKey(type: .internetLoss, hostID: nil)
        lastSentMonotonicAt[key] = monotonicNow()
    }

    public mutating func evaluateInternetLoss(
        results: [PingResult],
        at date: Date = Date()
    ) -> AlertDecision? {
        guard let decision = internetLossCandidate(results: results, at: date) else { return nil }
        commitInternetLoss(at: date)
        return decision
    }

    /// Evaluates and immediately commits. Use ``diagnosisAlertCandidate(_:at:)`` +
    /// ``commit(_:)`` instead when the caller may still suppress the alert.
    public mutating func evaluateDiagnosis(
        _ diagnosis: NetworkPerspectiveDiagnosis,
        at date: Date = Date()
    ) -> AlertDecision? {
        guard let candidate = diagnosisAlertCandidate(diagnosis, at: date) else { return nil }
        commit(candidate)
        return candidate.decision
    }

    /// Runs the streak/signature bookkeeping for this diagnosis and returns the
    /// alert the engine would emit, without committing cooldown state.
    public mutating func diagnosisAlertCandidate(
        _ diagnosis: NetworkPerspectiveDiagnosis,
        at _: Date = Date()
    ) -> DiagnosisAlertCandidate? {
        guard rules.isEnabled else { return nil }

        let signature = diagnosis.alertSignature
        lastDiagnosisSignature = signature

        if diagnosis.verdict == .allReachable {
            diagnosisStreakSignature = nil
            diagnosisStreakCount = 0
            lastAlertedDiagnosisSignature = nil
            return nil
        }

        if diagnosisStreakSignature == signature {
            diagnosisStreakCount += 1
        } else {
            diagnosisStreakSignature = signature
            diagnosisStreakCount = 1
        }

        let candidate = alertCandidate(for: diagnosis)
        guard let candidate else { return nil }
        guard rules.alertTypes.contains(candidate.type) else { return nil }
        if candidate.type == .pathDegraded {
            guard diagnosisStreakCount >= rules.pathDegradedConsecutiveSamples else { return nil }
        }
        guard signature != lastAlertedDiagnosisSignature else { return nil }
        guard shouldSend(candidate.type) else { return nil }
        return DiagnosisAlertCandidate(
            decision: candidate.decision,
            type: candidate.type,
            signature: signature
        )
    }

    /// Records that `candidate` was actually delivered, starting its cooldown and
    /// deduplicating the diagnosis signature.
    public mutating func commit(_ candidate: DiagnosisAlertCandidate) {
        let key = CooldownKey(type: candidate.type, hostID: nil)
        lastSentMonotonicAt[key] = monotonicNow()
        lastAlertedDiagnosisSignature = candidate.signature
    }

    private func shouldSend(_ type: AlertType, hostID: UUID? = nil) -> Bool {
        let key = CooldownKey(type: type, hostID: hostID)
        guard let lastMonotonic = lastSentMonotonicAt[key] else { return true }
        // Always enforce cooldown with monotonic elapsed time: wall-clock
        // dates stay on alert candidates for display, but backward/forward
        // jumps can neither bypass nor indefinitely block a cooldown.
        return lastMonotonic.duration(to: monotonicNow()) >= .seconds(rules.cooldown.seconds)
    }

    private func alertCandidate(for diagnosis: NetworkPerspectiveDiagnosis) -> (type: AlertType, decision: AlertDecision)? {
        if diagnosis.confidence != .high {
            if rules.diagnosisSensitivity == .conservative {
                return nil
            }
            if rules.diagnosisSensitivity == .sensitive {
                return specificAlertCandidate(for: diagnosis)
            }
            switch diagnosis.verdict {
            case .localNetworkDown, .ispPathDown, .upstreamDown, .remoteServiceDown, .multipleFailures:
                return (.internetLoss, .internetLoss)
            case let .partialDegradation(tier):
                return (.pathDegraded, .pathDegraded(tier: tier))
            case .noData, .allReachable:
                return nil
            }
        }

        return specificAlertCandidate(for: diagnosis)
    }

    private func specificAlertCandidate(for diagnosis: NetworkPerspectiveDiagnosis) -> (type: AlertType, decision: AlertDecision)? {
        switch diagnosis.verdict {
        case .localNetworkDown:
            return (.localNetworkDown, .localNetworkDown)
        case .ispPathDown:
            return (.ispPathDown, .ispPathDown)
        case .upstreamDown:
            return (.upstreamDown, .upstreamDown)
        case let .remoteServiceDown(hostIDs):
            return (.remoteServiceDown, .remoteServiceDown(hostIDs: hostIDs))
        case let .partialDegradation(tier):
            return (.pathDegraded, .pathDegraded(tier: tier))
        case let .multipleFailures(hostIDs):
            // The decision renders as a remote-services-down notification, so
            // gating and cooldown must use the matching alert type: otherwise a
            // user's .remoteServiceDown preference is ignored in favor of .hostDown.
            return (.remoteServiceDown, .remoteServiceDown(hostIDs: hostIDs))
        case .noData, .allReachable:
            return nil
        }
    }
}

private extension NetworkPerspectiveDiagnosis {
    var alertSignature: String {
        switch verdict {
        case .noData: "noData"
        case .allReachable: "allReachable"
        case .localNetworkDown: "localNetworkDown"
        case .ispPathDown: "ispPathDown"
        case .upstreamDown: "upstreamDown"
        case let .remoteServiceDown(hostIDs):
            "remoteServiceDown:\(hostIDs.map(\.uuidString).sorted().joined(separator: ","))"
        case let .partialDegradation(tier):
            "partialDegradation:\(tier.rawValue)"
        case let .multipleFailures(hostIDs):
            "multipleFailures:\(hostIDs.map(\.uuidString).sorted().joined(separator: ","))"
        }
    }
}
