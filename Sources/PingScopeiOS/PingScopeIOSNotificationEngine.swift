import Foundation
import PingScopeCore
import os

public enum PingScopeIOSNotificationAuthorization: Equatable, Sendable {
    case notDetermined
    case denied
    case authorized
    case provisional
    case unknown

    var permitsScheduling: Bool {
        self == .authorized || self == .provisional
    }

    public var needsConsentCheck: Bool {
        self == .notDetermined || self == .unknown
    }

    /// Reading notification settings runs before monitoring can start. If the
    /// system never calls back, leave alerts disabled until the next refresh.
    public static func lookup(
        timeout: Duration = .seconds(1),
        register: @escaping @Sendable (@escaping @Sendable (Self) -> Void) -> Void
    ) async -> Self {
        let outcome = await TimeoutRace.run(timeout, joinTimeout: .zero) {
            let result = AsyncFirstResult<Self>()
            register { status in
                Task { await result.finish(status) }
            }
            return try await result.value()
        }
        guard case let .success(status) = outcome else { return .unknown }
        return status
    }
}

private let notificationLogger = Logger(
    subsystem: "com.hadm.PingScope",
    category: "NotificationDelivery"
)

public struct PingScopeIOSNotificationRequest: Equatable, Sendable {
    public let title: String
    public let body: String

    public init(title: String, body: String) {
        self.title = title
        self.body = body
    }

    public init(decision: AlertDecision, hosts: [HostConfig]) {
        func hostName(_ id: UUID) -> String {
            hosts.first { $0.id == id }?.displayName ?? "Host"
        }

        switch decision {
        case let .hostDown(hostID):
            title = "\(hostName(hostID)) is down"
            body = "PingScope has reached the configured failure threshold."
        case let .recovered(hostID):
            title = "\(hostName(hostID)) recovered"
            body = "Latency measurements are receiving responses again."
        case let .highLatency(hostID):
            title = "High latency on \(hostName(hostID))"
            body = "Latency crossed the configured notification threshold."
        case let .networkChange(previousGateway, currentGateway):
            title = "Network changed"
            body = "Gateway changed from \(previousGateway ?? "none") to \(currentGateway ?? "none")."
        case .internetLoss:
            title = "Internet connection lost"
            body = "Failed probes reached your internet-loss threshold."
        case let .networkStatus(status):
            title = status.displayName
            body = "PingScope detected a network status change."
        case .localNetworkDown:
            title = "Local network down"
            body = "PingScope thinks the router or local gateway is the failing boundary."
        case .ispPathDown:
            title = "ISP path down"
            body = "The local gateway responds, but the ISP or modem path does not."
        case .upstreamDown:
            title = "Internet path down"
            body = "Local connectivity is available, but upstream internet checks are failing."
        case let .remoteServiceDown(hostIDs):
            let names = hostIDs.prefix(3).map(hostName).joined(separator: ", ")
            let extra = hostIDs.count > 3 ? ", +\(hostIDs.count - 3) more" : ""
            title = hostIDs.count == 1 ? "\(names) is unreachable" : "Remote services unreachable"
            body = "\(names)\(extra) failed while inner network checks were reachable."
        case let .pathDegraded(tier):
            title = "\(tier.settingsName) degraded"
            body = "PingScope detected slow or unreliable responses on this part of the path."
        case .pathRecovered:
            title = "Network path recovered"
            body = "PingScope measurements are reachable again."
        }
    }
}

public protocol PingScopeIOSNotificationScheduling: Sendable {
    func authorizationStatus() async -> PingScopeIOSNotificationAuthorization
    func requestAuthorization() async -> Bool
    func schedule(_ request: PingScopeIOSNotificationRequest) async throws
}

public enum PingScopeIOSNotificationRuleSource {
    public static func persistedRules(in defaults: UserDefaults = .standard) -> NotificationRuleSet {
        defaults.notificationRules ?? NotificationRuleSet()
    }
}

/// Converts the same result/status transitions used by the live monitor UI into
/// Core alert decisions, then schedules only decisions allowed by iOS consent.
public actor PingScopeIOSNotificationEngine {
    private struct PendingScheduleKey: Hashable, Sendable {
        let hostLifetime: UUID
        let type: AlertType
        let highLatencyStreakID: UUID?
    }

    private let center: any PingScopeIOSNotificationScheduling
    private let scheduleTimeout: Duration
    private var decisionEngine: AlertDecisionEngine
    private var hosts: [HostConfig]
    private var hostByID: [UUID: HostConfig]
    private var includesAllHosts: Bool
    private var latestResultByHostID: [UUID: PingResult] = [:]
    // An aggregate request may suspend across additional samples. The
    // original down edge remains valid until this particular outage ends.
    private var downEdgeByHostID: [UUID: UUID] = [:]
    // Consent, rejection and a late reply can all span multiple samples.
    // Keep one delivery attempt per outage until acceptance or recovery.
    private struct DeferredOutage: Sendable {
        let id = UUID()
        var attempt: PendingDelivery?
        var hasRecovered = false
        var recovery: AlertDecisionEngine.TransitionAlertCandidate?
    }
    private var deferredOutages: [UUID: DeferredOutage] = [:]
    private var cachedAuthorization: PingScopeIOSNotificationAuthorization?
    private let monotonicNow: @Sendable () -> ContinuousClock.Instant
    private var retryAuthorizationAt: ContinuousClock.Instant?
    private var authorizationLookup: UInt64 = 0
    private var appliedAuthorizationLookup: UInt64 = 0
    /// A removal followed by re-adding the same UUID starts a new lifetime.
    private var hostLifetimeByID: [UUID: UUID]
    /// Decisions with a schedule currently in flight. Commit happens after
    /// scheduling, so an overlapping ingest could otherwise generate and
    /// schedule the same transition twice before the first commits.
    private var pendingTransitions: [PendingScheduleKey: PendingDelivery] = [:]
    private enum NetworkAlert: Hashable, Sendable { case change, internetLoss }

    private struct PendingDelivery: Sendable {
        let id = UUID()
        var timedOutAt: ContinuousClock.Instant?
    }

    private var pendingNetworkAlerts: [NetworkAlert: PendingDelivery] = [:]

    public init(
        center: any PingScopeIOSNotificationScheduling,
        rules: NotificationRuleSet = NotificationRuleSet(),
        hosts: [HostConfig] = [],
        includesAllHosts: Bool = false,
        scheduleTimeout: Duration = .seconds(5),
        monotonicNow: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now }
    ) {
        let sanitizedHosts = HostConfig.sanitizedHosts(hosts)
        self.center = center
        self.scheduleTimeout = scheduleTimeout
        self.monotonicNow = monotonicNow
        self.decisionEngine = AlertDecisionEngine(rules: rules, monotonicNow: monotonicNow)
        self.hosts = sanitizedHosts
        self.hostByID = Dictionary(uniqueKeysWithValues: sanitizedHosts.map { ($0.id, $0) })
        self.hostLifetimeByID = Dictionary(uniqueKeysWithValues: sanitizedHosts.map { ($0.id, UUID()) })
        self.includesAllHosts = includesAllHosts
    }

    @discardableResult
    public func requestAuthorizationIfNeeded() async -> Bool {
        await requestAuthorizationStatusIfNeeded().permitsScheduling
    }

    /// Recheck before prompting. A timeout alone never authorizes a prompt.
    public func requestAuthorizationStatusIfNeeded() async -> PingScopeIOSNotificationAuthorization {
        let status = await refreshAuthorization()
        guard status == .notDetermined, !Task.isCancelled else { return status }
        if await center.requestAuthorization(), cachedAuthorization != .denied {
            // Foreground activation can start a newer read while the prompt's
            // confirmation is pending. Both reads must see the same grant.
            cachedAuthorization = .authorized
        }
        return await refreshAuthorization()
    }

    @discardableResult
    public func refreshAuthorization() async -> PingScopeIOSNotificationAuthorization {
        authorizationLookup &+= 1
        let lookup = authorizationLookup
        let status = await center.authorizationStatus()
        // Foreground refresh and the consent task can overlap. An older
        // completion must not undo a newer grant or revocation in the UI or cache.
        guard lookup > appliedAuthorizationLookup else { return cachedAuthorization ?? .unknown }
        appliedAuthorizationLookup = lookup
        // Use a successful prompt while settings catch up, but recheck it on
        // the same schedule as a timed-out read. Never override a denial.
        let pendingConfirmation = status.needsConsentCheck && cachedAuthorization?.permitsScheduling == true
        let authorization = pendingConfirmation ? (cachedAuthorization ?? status) : status
        if authorization == .denied { deferredOutages.removeAll() }
        cachedAuthorization = authorization
        retryAuthorizationAt = status == .unknown || pendingConfirmation
            ? monotonicNow().advanced(by: .seconds(30)) : nil
        return authorization
    }

    public func update(hosts: [HostConfig], includesAllHosts: Bool) {
        let sanitizedHosts = HostConfig.sanitizedHosts(hosts)
        // A reused UUID at another endpoint must not inherit a streak,
        // cooldown or late delivery from the previous endpoint.
        let updatedHosts = Dictionary(uniqueKeysWithValues: sanitizedHosts.map { ($0.id, $0) })
        let retainedIDs = Set(sanitizedHosts.compactMap { host -> UUID? in
            guard let previous = hostByID[host.id], previous.address == host.address,
                  previous.probeConfigurationMethodKey == host.probeConfigurationMethodKey,
                  previous.port == host.port else { return nil }
            return host.id
        })
        deferredOutages = deferredOutages.filter { id, _ in
            guard retainedIDs.contains(id), let host = updatedHosts[id] else { return false }
            return host.isEnabled && host.hasSupportedMethod && host.notifications != .muted
        }
        let previousLifetimes = hostLifetimeByID.filter { retainedIDs.contains($0.key) }
        hostLifetimeByID = Dictionary(uniqueKeysWithValues: sanitizedHosts.map {
            ($0.id, previousLifetimes[$0.id] ?? UUID())
        })
        self.hosts = sanitizedHosts
        self.hostByID = updatedHosts
        self.includesAllHosts = includesAllHosts
        // Each controller resets its live health at session/scope reconfiguration;
        // stale results must not make the first new failure look like an
        // all-host internet outage.
        latestResultByHostID.removeAll(keepingCapacity: true)
        downEdgeByHostID.removeAll(keepingCapacity: true)
        let lifetimes = Set(hostLifetimeByID.values)
        pendingTransitions = pendingTransitions.filter { lifetimes.contains($0.key.hostLifetime) }
        decisionEngine.prune(activeHostIDs: retainedIDs)
    }

    public func update(rules: NotificationRuleSet) {
        if !rules.isEnabled || !rules.alertTypes.contains(.hostDown) {
            deferredOutages.removeAll()
        }
        decisionEngine.rules = rules
    }

    public func ingest(
        _ result: PingResult,
        previousStatus: HealthStatus,
        currentStatus: HealthStatus
    ) async {
        let authorized = await permitsScheduling()
        guard let host = hostByID[result.hostID],
              host.isEnabled,
              host.hasSupportedMethod,
              host.notifications != .muted,
              let hostLifetime = hostLifetimeByID[result.hostID] else { return }

        if currentStatus == .down, deferredOutages[result.hostID]?.hasRecovered == true {
            // Drop a superseded recovery, but the system may still accept the
            // original down request. Keep its retry deadline across flaps.
            if deferredOutages[result.hostID]?.attempt != nil {
                deferredOutages[result.hostID]?.recovery = nil
                deferredOutages[result.hostID]?.hasRecovered = false
            } else {
                deferredOutages[result.hostID] = nil
            }
        }
        if currentStatus != .down || previousStatus != .down {
            downEdgeByHostID[result.hostID] = currentStatus == .down ? result.id : nil
        }
        let deferred = deferredOutages[result.hostID]
        guard authorized else {
            if currentStatus != .down { deferredOutages[result.hostID] = nil }
            if cachedAuthorization?.needsConsentCheck == true, currentStatus == .down, previousStatus != .down,
               decisionEngine.rules.isEnabled, decisionEngine.rules.alertTypes.contains(.hostDown) {
                if deferred == nil { deferredOutages[result.hostID] = DeferredOutage() }
            }
            return
        }
        latestResultByHostID[result.hostID] = result
        var transitionCandidate = decisionEngine.transitionAlertCandidate(
            result: result,
            previousStatus: deferred != nil && currentStatus == .down ? .healthy : previousStatus,
            currentStatus: currentStatus
        )
        if let deferred, currentStatus != .down {
            if transitionCandidate?.type == .recovered {
                // Only an in-flight request can still announce this outage.
                if deferred.attempt != nil { deferredOutages[result.hostID]?.recovery = transitionCandidate }
                transitionCandidate = nil
            }
            if deferred.attempt != nil {
                deferredOutages[result.hostID]?.hasRecovered = true
            } else if deferred.recovery == nil {
                deferredOutages[result.hostID] = nil
            }
        }

        // Coalesce the outage request only. Another host can cross its own
        // threshold while the first request is suspended and may still fail.
        if let internetLoss = internetLossDecision(at: result.timestamp),
           await scheduleNetworkAlert(internetLoss, type: .internetLoss) {
            if let deferred, deferredOutages[result.hostID]?.id == deferred.id {
                deferredOutages[result.hostID] = nil
            }
            return
        }

        if let transitionCandidate {
            // Revalidate mute policy and current rules too: update() can mute
            // the host or disable/remove the candidate alert type while the
            // internet-loss request was awaiting without changing its UUID.
            let highLatencyStillQualifies = transitionCandidate.type != .highLatency
                || (result.latency.map { $0 >= decisionEngine.rules.latencyThreshold } ?? false)
            let sameOutage = transitionCandidate.type == .hostDown && downEdgeByHostID[result.hostID] == result.id
            guard hostLifetimeByID[result.hostID] == hostLifetime,
                  let currentHost = hostByID[transitionCandidate.hostID],
                  currentHost.hasSupportedMethod,
                  currentHost.isEnabled,
                  currentHost.notifications != .muted,
                  sameOutage || latestResultByHostID[transitionCandidate.hostID]?.id == result.id,
                  highLatencyStillQualifies,
                  decisionEngine.rules.isEnabled,
                  decisionEngine.rules.alertTypes.contains(transitionCandidate.type),
                  transitionCandidate.type != .recovered || decisionEngine.rules.notifyOnRecovery,
                  decisionEngine.canDeliver(transitionCandidate) else {
                return
            }
            if transitionCandidate.type == .hostDown {
                let outage = deferred ?? DeferredOutage()
                if deferred == nil { deferredOutages[result.hostID] = outage }
                await scheduleDeferredOutage(transitionCandidate, outageID: outage.id)
                return
            }
            let pendingKey = PendingScheduleKey(
                hostLifetime: hostLifetime,
                type: transitionCandidate.type,
                highLatencyStreakID: transitionCandidate.type == .highLatency
                    ? transitionCandidate.highLatencyStreakID : nil
            )
            guard canAttemptDelivery(after: pendingTransitions[pendingKey]) else { return }
            // Distinct streaks may both be in flight. Retain their replies
            // until the timeout grace period expires, even if the newer
            // streak was delivered first.
            pendingTransitions = pendingTransitions.filter { !canAttemptDelivery(after: $0.value) }
            let attempt = PendingDelivery()
            pendingTransitions[pendingKey] = attempt
            let candidate = transitionCandidate
            await schedule(candidate.decision) { [weak self] accepted in
                await self?.finishTransition(candidate, key: pendingKey, attemptID: attempt.id, accepted: accepted)
            }
            if pendingTransitions[pendingKey]?.id == attempt.id {
                pendingTransitions[pendingKey]?.timedOutAt = monotonicNow()
            }
        }
    }

    private func finishTransition(
        _ candidate: AlertDecisionEngine.TransitionAlertCandidate,
        key: PendingScheduleKey,
        attemptID: UUID,
        accepted: Bool
    ) {
        guard pendingTransitions[key]?.id == attemptID else { return }
        pendingTransitions[key] = nil
        // Only a confirmed schedule consumes cooldown, even for a late reply.
        guard accepted, hostLifetimeByID[candidate.hostID] == key.hostLifetime else { return }
        decisionEngine.commit(candidate)
    }

    private func scheduleDeferredOutage(
        _ candidate: AlertDecisionEngine.TransitionAlertCandidate,
        outageID: UUID
    ) async {
        let hostID = candidate.hostID
        guard let outage = deferredOutages[hostID], outage.id == outageID,
              canAttemptDelivery(after: outage.attempt) else { return }
        let attempt = PendingDelivery()
        deferredOutages[hostID]?.attempt = attempt
        await schedule(candidate.decision) { [weak self] accepted in
            await self?.finishDeferredOutage(candidate, attemptID: attempt.id, delivered: accepted)
        }
        if deferredOutages[hostID]?.attempt?.id == attempt.id {
            deferredOutages[hostID]?.attempt?.timedOutAt = monotonicNow()
        }
    }

    private func finishDeferredOutage(
        _ candidate: AlertDecisionEngine.TransitionAlertCandidate,
        attemptID: UUID,
        delivered: Bool
    ) {
        let hostID = candidate.hostID
        guard let outage = deferredOutages[hostID], outage.attempt?.id == attemptID else { return }
        if delivered {
            decisionEngine.commit(candidate)
            if let recovery = outage.recovery {
                deferredOutages[hostID]?.attempt = nil
                // The timed-out schedule task is cancelled. Let the confirmed
                // recovery run independently and recheck ownership on entry.
                Task { [weak self] in
                    await self?.deliverLateRecovery(recovery, outageID: outage.id)
                }
            } else {
                deferredOutages[hostID] = nil
            }
        } else if outage.hasRecovered {
            deferredOutages[hostID] = nil
        } else {
            deferredOutages[hostID]?.attempt = nil
        }
    }

    private func deliverLateRecovery(_ candidate: AlertDecisionEngine.TransitionAlertCandidate, outageID: UUID) async {
        let id = candidate.hostID
        guard deferredOutages[id]?.id == outageID else { return }
        deferredOutages[id] = nil
        guard let lifetime = hostLifetimeByID[id], cachedAuthorization?.permitsScheduling == true,
              decisionEngine.rules.isEnabled, decisionEngine.rules.notifyOnRecovery,
              decisionEngine.rules.alertTypes.contains(.recovered), decisionEngine.canDeliver(candidate) else { return }
        if await schedule(candidate.decision), hostLifetimeByID[id] == lifetime {
            decisionEngine.commit(candidate)
        }
    }

    public func evaluateNetworkChange(
        previousGateway: String?,
        currentGateway: String?,
        at date: Date = Date()
    ) async {
        guard await permitsScheduling() else { return }
        guard let decision = decisionEngine.networkChangeCandidate(
            previousGateway: previousGateway, currentGateway: currentGateway, at: date
        ) else { return }
        _ = await scheduleNetworkAlert(decision, type: .change)
    }

    // A timed-out add can still succeed. Suppress only the same alert
    // until a reply or one cooldown interval, then permit a new owner.
    private func canAttemptDelivery(after pending: PendingDelivery?) -> Bool {
        guard !Task.isCancelled else { return false }
        guard let pending else { return true }
        guard let timeout = pending.timedOutAt else { return false }
        return timeout.duration(to: monotonicNow()) >= decisionEngine.rules.cooldown
    }

    private func scheduleNetworkAlert(_ decision: AlertDecision, type: NetworkAlert) async -> Bool {
        guard canAttemptDelivery(after: pendingNetworkAlerts[type]) else { return false }
        let pending = PendingDelivery()
        pendingNetworkAlerts[type] = pending
        let delivered = await schedule(decision) { [weak self] accepted in
            await self?.finishNetworkAlert(type, id: pending.id, delivered: accepted)
        }
        if pendingNetworkAlerts[type]?.id == pending.id {
            pendingNetworkAlerts[type]?.timedOutAt = monotonicNow()
        }
        return delivered
    }

    private func finishNetworkAlert(_ type: NetworkAlert, id: UUID, delivered: Bool) {
        guard pendingNetworkAlerts[type]?.id == id else { return }
        pendingNetworkAlerts[type] = nil
        guard delivered else { return }
        switch type {
        case .change: decisionEngine.commitNetworkChange()
        case .internetLoss: decisionEngine.commitInternetLoss()
        }
    }

    private func internetLossDecision(at date: Date) -> AlertDecision? {
        guard includesAllHosts else { return nil }
        let alertableHosts = hosts.filter { $0.isEnabled && $0.hasSupportedMethod && $0.notifications != .muted }
        guard !alertableHosts.isEmpty else { return nil }
        let latestResults = alertableHosts.compactMap { latestResultByHostID[$0.id] }
        guard latestResults.count == alertableHosts.count else { return nil }
        return decisionEngine.internetLossCandidate(results: latestResults, at: date)
    }

    private func permitsScheduling() async -> Bool {
        // A missing system reply is transient. Retry on a later sample without
        // requesting consent or starting a lookup for every host on each tick.
        if let deadline = retryAuthorizationAt, monotonicNow() >= deadline {
            retryAuthorizationAt = nil
            return await refreshAuthorization().permitsScheduling
        }
        if let cachedAuthorization {
            return cachedAuthorization.permitsScheduling
        }
        return await refreshAuthorization().permitsScheduling
    }

    @discardableResult
    private func schedule(
        _ decision: AlertDecision,
        completion: (@Sendable (Bool) async -> Void)? = nil
    ) async -> Bool {
        let request = PingScopeIOSNotificationRequest(decision: decision, hosts: hosts)
        let result = await TimeoutRace.run(scheduleTimeout, joinTimeout: .zero) { [center] in
            do {
                try await center.schedule(request)
                await completion?(true)
            } catch {
                await completion?(false)
                throw error
            }
        }
        switch result {
        case .success: return true
        case .cancelled: return false
        case .timeout:
            notificationLogger.error("Notification delivery timed out category=\(decision.logCategory, privacy: .public)")
            return false
        case let .failure(failure):
            let error = failure.error
            // Authorization may have been revoked since it was cached;
            // force a re-read on the next ingest instead of trusting it.
            cachedAuthorization = nil
            appliedAuthorizationLookup = authorizationLookup
            retryAuthorizationAt = nil
            notificationLogger.error(
                "Notification delivery failed category=\(decision.logCategory, privacy: .public) error=\(error.localizedDescription, privacy: .private)"
            )
            return false
        }
    }
}
