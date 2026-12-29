import Foundation
import PingScopeCore

extension PingScopeModel {
    func refreshNetworkEndpoints(removeMissingStarlink: Bool, retryDelays: [Duration] = []) {
        endpointRefreshTask?.cancel()
        endpointRefreshTask = Task { [weak self] in
            guard let gatewayDetector = self?.gatewayDetector,
                  let gatewayEndpointResolver = self?.gatewayEndpointResolver,
                  let starlinkDetector = self?.starlinkDetector else { return }
            let detect = {
                await Self.detectNetworkEndpointResult(
                    gatewayDetector: gatewayDetector,
                    gatewayEndpointResolver: gatewayEndpointResolver,
                    starlinkDetector: starlinkDetector,
                    removeMissingStarlink: removeMissingStarlink
                )
            }
            var result = await detect()
            guard !Task.isCancelled else { return }
            do {
                guard let self else { return }
                self.handleGatewayObservation(result.gatewayOutcome, resolvedHost: result.resolvedGateway)
                self.reconcileStarlinkDetection(result.starlinkOutcome, removeMissing: result.removeMissingStarlink)
            }
            for delay in retryDelays {
                guard !Task.isCancelled else { return }
                try? await Task.sleep(for: delay.jittered())
                guard !Task.isCancelled else { return }
                result = await detect()
                guard !Task.isCancelled else { return }
                do {
                    guard let self else { return }
                    self.handleGatewayObservation(result.gatewayOutcome, resolvedHost: result.resolvedGateway)
                    self.reconcileStarlinkDetection(result.starlinkOutcome, removeMissing: result.removeMissingStarlink)
                }
            }
        }
    }

    func performNetworkEndpointDetection(removeMissingStarlink: Bool) async {
        let result = await Self.detectNetworkEndpointResult(
            gatewayDetector: gatewayDetector,
            gatewayEndpointResolver: gatewayEndpointResolver,
            starlinkDetector: starlinkDetector,
            removeMissingStarlink: removeMissingStarlink
        )
        guard !Task.isCancelled else { return }
        handleGatewayObservation(result.gatewayOutcome, resolvedHost: result.resolvedGateway)
        reconcileStarlinkDetection(result.starlinkOutcome, removeMissing: result.removeMissingStarlink)
    }

    nonisolated static func detectNetworkEndpointResult(
        gatewayDetector: DefaultGatewayDetector,
        gatewayEndpointResolver: DefaultGatewayEndpointResolver,
        starlinkDetector: StarlinkDishDetector,
        removeMissingStarlink: Bool
    ) async -> NetworkEndpointDetectionResult {
        DebugLog.write("network endpoint refresh started removeMissingStarlink=\(removeMissingStarlink)")
        async let gatewayOutcome = gatewayDetector.detectionOutcome()
        async let starlinkOutcome = starlinkDetector.detectionOutcome(timeout: .seconds(5))
        let gateway = await gatewayOutcome
        let resolvedGateway = await resolvedGatewayHost(from: gateway, resolver: gatewayEndpointResolver)
        let outcome = await starlinkOutcome
        return NetworkEndpointDetectionResult(
            gatewayOutcome: gateway,
            resolvedGateway: resolvedGateway,
            starlinkOutcome: outcome,
            removeMissingStarlink: removeMissingStarlink
        )
    }

    nonisolated static func resolvedGatewayHost(
        from outcome: DefaultGatewayDetector.DetectionOutcome,
        resolver: DefaultGatewayEndpointResolver
    ) async -> HostConfig? {
        guard case let .detected(host) = outcome else { return nil }
        return await resolver.resolve(address: host.address)
    }

    func reconcileStarlinkDetection(_ outcome: StarlinkDishDetector.DetectionOutcome, removeMissing: Bool) {
        switch outcome {
        case let .detected(host):
            syncStarlinkHost(host)
        case .notFound:
            DebugLog.write("starlink discovery pass missed removeMissing=\(removeMissing)")
            if removeMissing {
                removeStaleStarlinkHosts()
            }
        case .failed:
            DebugLog.write("starlink discovery failed removeMissing=\(removeMissing)")
        case .cancelled:
            DebugLog.write("starlink discovery cancelled removeMissing=\(removeMissing)")
        case .timedOut:
            // Slow dish, not a missing one: never remove the configured host.
            DebugLog.write("starlink discovery timed out removeMissing=\(removeMissing)")
        }
    }

    func syncStarlinkHost(_ host: HostConfig) {
        if !allowsLocalNetworkProbes {
            allowsLocalNetworkProbes = true
        }

        performAutomaticHostMutation { [weak self] runtime in
            guard let self else { return }
            let previousSnapshot = await runtime.currentSnapshot()
            // Start from the existing host so user customisations (interval,
            // timeout, thresholds, colour, tier, name) survive re-detection:
            // only the dish identity fields follow the detector's preset.
            // Preserve saved order. Only migrate a name match from a known
            // TCP preset, never an unrelated check that happens to share it.
            let existing = previousSnapshot.hosts.first { saved in
                guard saved.hasSupportedMethod else { return false }
                if saved.method == .starlink || (saved.address == host.address && saved.port == host.port) {
                    return true
                }
                return saved.method == .tcp && saved.displayName == host.displayName
                    && HostConfig.starlinkDiscoveryCandidates.contains {
                        $0.address == saved.address && $0.port == saved.port
                    }
            }
            var starlinkHost = existing ?? host
            starlinkHost.address = host.address
            starlinkHost.method = host.method
            starlinkHost.port = host.port

            let isExisting = existing != nil
            DebugLog.write("starlink dish detected address=\(DebugLog.redacted(starlinkHost.address)) existing=\(isExisting)")
            if let existing, existing == starlinkHost {
                self.recordCompletedStarlinkObservation(for: starlinkHost.id, observedHosts: previousSnapshot.hosts)
                self.updateDetectedHostDraftEndpoint(from: starlinkHost, replacing: existing)
                return
            }
            await runtime.upsertHost(starlinkHost)
            self.recordCompletedStarlinkObservation(for: starlinkHost.id, observedHosts: previousSnapshot.hosts)
            // Deliberately no loadDraft for an in-progress edit of this host:
            // reloading would silently discard the user's unsaved draft. The
            // detected endpoint fields (address, method, port) follow the
            // detector only while untouched, preserving intentional edits too.
            if let existing {
                self.updateDetectedHostDraftEndpoint(from: starlinkHost, replacing: existing)
            }
            // Compute the primary from the committed snapshot inside the
            // queued mutation, not at enqueue time: a user explicitly
            // choosing a primary in between must not be overridden.
            let committed = await runtime.currentSnapshot()
            if let preferredPrimaryID = Self.preferredPrimaryAfterStarlinkSync(starlinkHost, in: committed) {
                await runtime.selectPrimaryHost(preferredPrimaryID)
            }
            DebugLog.write("starlink host upsert requested address=\(DebugLog.redacted(starlinkHost.address))")
        }
    }

    private func recordCompletedStarlinkObservation(for hostID: UUID, observedHosts: [HostConfig]) {
        // Keep evidence for other matched hosts until their queued Saves run,
        // without retaining IDs beyond the latest observed topology plus an insertion.
        let retainedIDs = Set(observedHosts.map(\.id)).union([hostID])
        completedAutomaticStarlinkObservations = completedAutomaticStarlinkObservations.filter {
            retainedIDs.contains($0.key)
        }
        completedAutomaticStarlinkObservations[hostID] = UUID()
    }

    static func preferredPrimaryAfterStarlinkSync(_ starlinkHost: HostConfig, in snapshot: RuntimeSnapshot) -> UUID? {
        let gatewayHost = snapshot.hosts.first { $0.displayName == "Default Gateway" }
        if gatewayHost?.address == starlinkHost.address {
            return nil
        }
        // HostStore already resolved automatic takeovers. Selecting the
        // current primary again would turn a fallback into a user choice.
        if let primary = snapshot.primaryHost,
           primary.id == starlinkHost.id || primary.method != .starlink {
            return nil
        }
        let preferred = HostConfig.preferredPrimary(in: snapshot.hosts)?.id
        return preferred == snapshot.primaryHost?.id ? nil : preferred
    }

    func removeStaleStarlinkHosts() {
        performAutomaticHostMutation { [weak self] runtime in
            let removedIDs = await runtime.removeStarlinkHosts()
            if let editingHostID = self?.editingHostID, removedIDs.contains(editingHostID) {
                self?.clearDraftHost()
            }
            DebugLog.write("stale starlink removal completed count=\(removedIDs.count)")
        }
    }

    var managedGatewayDraftEndpointBaseline: HostConfig? {
        guard let baseline = detectedDraftEndpointBaseline,
              baseline.isManagedDefaultGateway,
              baseline.id == draftHostID,
              baseline.id == editingHostID || (isCreatingHost && pendingDraftEnablesLocalNetworkProbes) else { return nil }
        return baseline
    }

    var pendingDetectedGatewayDraftBaseline: HostConfig? {
        guard pendingDraftEnablesLocalNetworkProbes else { return nil }
        return managedGatewayDraftEndpointBaseline
    }

    func syncDefaultGatewayHost(_ resolvedHost: HostConfig) {
        if !allowsLocalNetworkProbes {
            allowsLocalNetworkProbes = true
        }

        performAutomaticHostMutation { [weak self] runtime in
            guard let self else { return }
            let previousSnapshot = await runtime.currentSnapshot()
            let existing = previousSnapshot.hosts.first(where: \.isManagedDefaultGateway)
            var updated = existing ?? resolvedHost
            // Discovery cannot infer the endpoint semantics of a newer probe.
            guard updated.hasSupportedMethod else { return }
            updated.address = resolvedHost.address
            if updated.preservedForeignTierRawValue == nil {
                updated.tier = resolvedHost.tier
            }
            updated.method = resolvedHost.method
            updated.port = resolvedHost.port
            if let existing, existing == updated {
                self.completedAutomaticGatewayObservation = (UUID(), updated.id)
                self.updateDetectedHostDraftEndpoint(from: updated, replacing: existing)
                self.reconcilePendingGatewayDraft(with: updated)
                return
            }

            if let existing {
                DebugLog.write("default gateway host updated from \(DebugLog.redacted(existing.address)) to \(DebugLog.redacted(resolvedHost.address)) method=\(resolvedHost.method.rawValue) port=\(resolvedHost.port.map(String.init) ?? "nil")")
            } else {
                DebugLog.write("default gateway host added address=\(DebugLog.redacted(resolvedHost.address)) method=\(resolvedHost.method.rawValue) port=\(resolvedHost.port.map(String.init) ?? "nil")")
            }
            // HostStore already preserves the selected ID on an upsert.
            // Re-selecting it would turn an automatic fallback into a user choice.
            await runtime.upsertHost(updated)
            self.completedAutomaticGatewayObservation = (UUID(), updated.id)
            // Deliberately no loadDraft for an in-progress edit of this host:
            // reloading would discard the user's unsaved draft. The detected
            // endpoint fields (address, method, port, tier) follow the resolver
            // only while untouched, preserving intentional endpoint edits too.
            if let existing {
                self.updateDetectedHostDraftEndpoint(from: updated, replacing: existing)
            }
            self.reconcilePendingGatewayDraft(with: updated)
        }
    }

    private func reconcilePendingGatewayDraft(with gateway: HostConfig) {
        guard let pending = pendingDetectedGatewayDraftBaseline,
              pending.id != gateway.id else { return }
        // Only the detected gateway draft adopts the committed identity.
        // The endpoint helper preserves fields the user has already edited.
        updateDetectedHostDraftEndpoint(from: gateway, replacing: pending)
        draftHostID = gateway.id
        editingHostID = gateway.id
        isCreatingHost = false
        detectedDraftEndpointBaseline?.id = gateway.id
    }

    func updateDetectedHostDraftEndpoint(from updated: HostConfig, replacing previous: HostConfig) {
        guard editingHostID == previous.id || pendingDetectedGatewayDraftBaseline?.id == previous.id else { return }
        var baseline = previous
        if let owned = detectedDraftEndpointBaseline, owned.id == previous.id {
            baseline = owned
        }
        let previousDraftEndpoint = (draftHostAddress, draftMethod, draftPort, draftNetworkTier)
        if draftHostAddress == baseline.address {
            draftHostAddress = updated.address
            baseline.address = updated.address
        }
        // Method and port form one endpoint; changing either preserves both.
        if draftMethod == baseline.method,
           draftPreservedForeignMethodRawValue == baseline.preservedForeignMethodRawValue,
           draftPort == Int(baseline.port ?? baseline.method.defaultPort ?? 0) {
            draftMethod = updated.method
            draftPort = Int(updated.port ?? updated.method.defaultPort ?? 0)
            draftPreservedForeignMethodRawValue = updated.preservedForeignMethodRawValue
            draftPreservedForeignPortWasNil = updated.preservedForeignMethodRawValue != nil && updated.port == nil
            baseline.method = updated.method
            baseline = baseline.preservingForeignMethodRawValue(updated.preservedForeignMethodRawValue)
            baseline.port = updated.port
        }
        if draftNetworkTier == baseline.tier,
           draftPreservedForeignTierRawValue == baseline.preservedForeignTierRawValue {
            draftNetworkTier = updated.tier
            draftPreservedForeignTierRawValue = updated.preservedForeignTierRawValue
            baseline.tier = updated.tier
        }
        detectedDraftEndpointBaseline = baseline
        if previousDraftEndpoint != (draftHostAddress, draftMethod, draftPort, draftNetworkTier) {
            invalidateDraftTest()
        }
    }

    func ensureLocalNetworkProbesForSelectedLocalHost(_ snapshot: RuntimeSnapshot) {
        guard let primaryHost = snapshot.primaryHost,
              primaryHost.requiresLocalNetworkPermission,
              !allowsLocalNetworkProbes else {
            return
        }
        allowsLocalNetworkProbes = true
    }
}

struct NetworkEndpointDetectionResult: Sendable {
    let gatewayOutcome: DefaultGatewayDetector.DetectionOutcome
    let resolvedGateway: HostConfig?
    let starlinkOutcome: StarlinkDishDetector.DetectionOutcome
    let removeMissingStarlink: Bool
}

private extension Duration {
    func jittered() -> Duration {
        let jitter = Double.random(in: 0...max(25, milliseconds * 0.1))
        return .milliseconds(milliseconds + jitter)
    }
}
