import Foundation

enum BroadOutageAggregateCandidate: Equatable {
    case internetLoss([PingResult])
    case pathRecovered
}

struct BroadOutageAlertCoordinator {
    private var aggregateInternetOutageActive = false
    private var pathAlertActive = false
    private var pendingAggregateRecovery = false
    private var remainingFailures: Set<UUID> = []
    private var hasIndependentFailure = false
    private var outageHostIDs: Set<UUID> = []
    private var recoverySuppressionHostIDs: Set<UUID> = []

    var isPathAlertActive: Bool {
        // A partial recovery still belongs to the delivered outage. Do not
        // replace it with a tier diagnosis that blocks the next threshold
        // crossing. Host transitions use the narrower suppression flags.
        pathAlertActive || (pendingAggregateRecovery && !hasIndependentFailure)
    }

    mutating func aggregateCandidate(
        hosts: [HostConfig],
        healthByHost: [UUID: HostHealth],
        rules: NotificationRuleSet
    ) -> BroadOutageAggregateCandidate? {
        let alertableHostIDs = Self.alertableHostIDs(hosts)
        // Only the original affected hosts own this outage. A newly added
        // host may have a transition suppressed by it, but must not inherit
        // that ownership after the original participants stop being alertable.
        outageHostIDs.formIntersection(alertableHostIDs)
        if outageHostIDs.isEmpty {
            aggregateInternetOutageActive = false
            pendingAggregateRecovery = false
            pathAlertActive = false
        }
        if !rules.alertTypes.contains(.internetLoss),
           aggregateInternetOutageActive || pendingAggregateRecovery {
            // Retire only aggregate ownership. Independently configured
            // tier diagnoses and previously suppressed recoveries stay valid.
            aggregateInternetOutageActive = false
            pendingAggregateRecovery = false
            pathAlertActive = false
            outageHostIDs.removeAll()
            remainingFailures.removeAll()
            hasIndependentFailure = false
        }
        guard rules.isEnabled, alertableHostIDs.count > 1 else {
            aggregateInternetOutageActive = false
            // Detection state must not outlive the configuration that produced
            // it: a flag left set while alerts are disabled would suppress
            // every alert for the next outage after re-enabling until a
            // healthy sample happens to arrive. A surviving original host
            // still owns diagnosis-path recovery (pathRecoveredAlertIfNeeded);
            // clearing merely because it is the only alertable host would
            // lose that recovery. Disjoint ownership was already retired above.
            if !rules.isEnabled {
                pathAlertActive = false
                pendingAggregateRecovery = false
            }
            if !pathAlertActive && !pendingAggregateRecovery {
                outageHostIDs.removeAll()
            }
            return nil
        }

        let latestResults = healthByHost.values
            .filter { alertableHostIDs.contains($0.hostID) }
            .compactMap(\.latestResult)
        guard latestResults.count == alertableHostIDs.count else { return nil }

        let failedHostIDs = Set(latestResults.filter(\.isConnectivityFailure).map(\.hostID))
        let failureRatio = Double(failedHostIDs.count) / Double(latestResults.count)
        let isOutage = failureRatio >= rules.internetLossFailureRatio

        if isOutage {
            guard rules.alertTypes.contains(.internetLoss) else { return nil }
            if aggregateInternetOutageActive {
                // A separate outage can start inside the previous cooldown.
                // Keep trying until its first alert. A partial recovery still
                // belongs to the original incident and needs no reminder.
                guard !pathAlertActive, !pendingAggregateRecovery else {
                    return nil
                }
                return .internetLoss(latestResults)
            }
            guard !pathAlertActive || pendingAggregateRecovery else { return nil }
            // Detection owns host-transition suppression even when the broad
            // notification is inside its cooldown. Keep disabled alert types
            // independent so users who opt out of internet-loss alerts still
            // receive the enabled per-host transitions.
            aggregateInternetOutageActive = true
            outageHostIDs = failedHostIDs
            recoverySuppressionHostIDs.formUnion(
                Self.currentFailingAlertableHostIDs(hosts: hosts, healthByHost: healthByHost)
            )
            return .internetLoss(latestResults)
        }

        // Below the threshold, a remaining failure must not suppress a new
        // outage. Keep the recovery notification pending until all hosts reply.
        if aggregateInternetOutageActive {
            aggregateInternetOutageActive = false
            pendingAggregateRecovery = pendingAggregateRecovery || pathAlertActive
            remainingFailures = failedHostIDs
            pathAlertActive = false
        }
        if pendingAggregateRecovery {
            // A persistent failure belongs to the original outage. A host
            // failing after it recovered can signal a different path problem.
            remainingFailures.formIntersection(failedHostIDs)
            hasIndependentFailure = !failedHostIDs.isSubset(of: remainingFailures)
        }
        if pendingAggregateRecovery, failedHostIDs.isEmpty {
            // The path has been observed recovered, so clear the flag whether
            // or not a recovery notification is currently deliverable.
            // Leaving it set would black out all alerts for a later outage
            // that begins while recovery delivery is disabled.
            pendingAggregateRecovery = false
            pathAlertActive = false
            outageHostIDs.removeAll()
            if shouldDeliverPathRecovered(rules: rules) {
                return .pathRecovered
            }
        }
        return nil
    }

    /// Called only when the path has been observed fully reachable. Clearing
    /// is unconditional; delivery depends on the current rules.
    mutating func pathRecoveredAlertIfNeeded(rules: NotificationRuleSet) -> AlertDecision? {
        let wasPathAlertActive = pathAlertActive || pendingAggregateRecovery
        pendingAggregateRecovery = false
        pathAlertActive = false
        outageHostIDs.removeAll()
        guard wasPathAlertActive, shouldDeliverPathRecovered(rules: rules) else { return nil }
        return .pathRecovered
    }

    mutating func recordDelivered(
        _ decision: AlertDecision,
        hosts: [HostConfig],
        healthByHost: [UUID: HostHealth]
    ) {
        switch decision {
        case .internetLoss, .localNetworkDown, .ispPathDown, .upstreamDown, .pathDegraded:
            if !aggregateInternetOutageActive, !pathAlertActive {
                outageHostIDs = Self.currentFailingAlertableHostIDs(hosts: hosts, healthByHost: healthByHost)
                if case .pathDegraded = decision {
                    let alertableHostIDs = Self.alertableHostIDs(hosts)
                    outageHostIDs.formUnion(healthByHost.values.compactMap { health in
                        alertableHostIDs.contains(health.hostID) && health.status == .degraded ? health.hostID : nil
                    })
                }
            }
            if decision == .internetLoss {
                aggregateInternetOutageActive = true
            }
            pathAlertActive = true
            recoverySuppressionHostIDs.formUnion(Self.currentFailingAlertableHostIDs(hosts: hosts, healthByHost: healthByHost))
        case .pathRecovered:
            aggregateInternetOutageActive = false
            pendingAggregateRecovery = false
            pathAlertActive = false
            outageHostIDs.removeAll()
        default:
            break
        }
    }

    mutating func shouldSuppressTransition(
        _ decision: AlertDecision,
        diagnosisAlert: AlertDecision?,
        aggregateAlert: AlertDecision?
    ) -> Bool {
        switch decision {
        case let .hostDown(hostID):
            if aggregateInternetOutageActive || pathAlertActive || aggregateAlert != nil || diagnosisAlert != nil {
                recoverySuppressionHostIDs.insert(hostID)
                return true
            }
            return false
        case let .recovered(hostID):
            if recoverySuppressionHostIDs.remove(hostID) != nil {
                return true
            }
            if aggregateAlert == .pathRecovered || pathAlertActive {
                return true
            }
            return false
        default:
            return false
        }
    }

    // A new endpoint starts with fresh health. The old endpoint can no
    // longer produce the recovery that would normally retire these markers.
    mutating func retireEndpoint(_ id: UUID) {
        recoverySuppressionHostIDs.remove(id)
        remainingFailures.remove(id)
        outageHostIDs.remove(id)
    }

    mutating func reset() {
        remainingFailures.removeAll()
        hasIndependentFailure = false
        aggregateInternetOutageActive = false
        pendingAggregateRecovery = false
        pathAlertActive = false
        outageHostIDs.removeAll()
        recoverySuppressionHostIDs.removeAll()
    }

    private func shouldDeliverPathRecovered(rules: NotificationRuleSet) -> Bool {
        rules.isEnabled
            && rules.notifyOnRecovery
            && rules.alertTypes.contains(.recovered)
    }

    private static func currentFailingAlertableHostIDs(
        hosts: [HostConfig],
        healthByHost: [UUID: HostHealth]
    ) -> Set<UUID> {
        let alertableHostIDs = alertableHostIDs(hosts)
        return Set(healthByHost.values.compactMap { health in
            guard alertableHostIDs.contains(health.hostID),
                  health.latestResult?.isConnectivityFailure == true else {
                return nil
            }
            return health.hostID
        })
    }

    private static func alertableHostIDs(_ hosts: [HostConfig]) -> Set<UUID> {
        Set(hosts.filter {
            $0.isEnabled && $0.notifications != .muted && $0.hasSupportedMethod
        }.map(\.id))
    }
}
