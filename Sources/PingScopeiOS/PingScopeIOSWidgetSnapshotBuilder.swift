import Foundation
import PingScopeCore

public enum PingScopeIOSWidgetSnapshotBuilder {
    public static let transportSampleLimit = 60

    public static func make(
        savedHosts: [HostConfig],
        liveSnapshots: [LiveMonitorSessionSnapshot],
        cachedRows: [PingScopeIOSHostRowSnapshot] = [],
        cachedSeries: [PingScopeIOSHostGraphSeries] = [],
        rememberedPrimaryHostID: UUID?,
        scope: WidgetMonitoringScope,
        generatedAt: Date,
        isMonitoringActive: Bool,
        allHostsSessionStartedAt: Date? = nil,
        includeRecentSamples: Bool = true,
        networkStatus: NetworkConnectivityStatus = .connected
    ) -> WidgetSnapshot {
        let savedHosts = HostConfig.sanitizedHosts(savedHosts).filter { $0.isEnabled && $0.hasSupportedMethod }
        // Shared/cloud state preserves the saved method. Match the endpoint
        // actually probed on iOS without rewriting that stored configuration.
        let hosts = BuildFlavor.appStore.normalizedHosts(savedHosts)
        let savedHostsByID = Dictionary(uniqueKeysWithValues: savedHosts.map { ($0.id, $0) })
        let hostsByID = Dictionary(uniqueKeysWithValues: hosts.map { ($0.id, $0) })
        var liveByHostID: [UUID: LiveMonitorSessionSnapshot] = [:]
        var staleLiveHostIDs: Set<UUID> = []
        for live in liveSnapshots {
            guard let savedHost = hostsByID[live.host.id] else { continue }
            if scope == .allHosts, let allHostsSessionStartedAt,
               live.session?.startedAt != allHostsSessionStartedAt {
                // Queued measurements can outlive their aggregate run even
                // when every saved endpoint is unchanged. Admit current-run
                // duplicates before choosing a snapshot for each host.
                continue
            }
            guard live.host.hasSameProbeConfiguration(as: savedHost) else {
                staleLiveHostIDs.insert(live.host.id)
                continue
            }
            if liveByHostID[live.host.id] == nil { liveByHostID[live.host.id] = live }
        }
        // History can span multiple endpoints for one saved UUID. Keep only
        // samples whose recorded endpoint still matches, including for peers
        // without a live snapshot. Mixed rows cannot prove their health came
        // from that endpoint, but their matching samples remain usable.
        var matchingFailureOnlyHosts = Set<UUID>()
        var cachedSeriesByHostID: [UUID: [PingResult]] = [:]
        for series in cachedSeries {
            guard let host = hostsByID[series.hostID] else { continue }
            let matchingSamples = series.samples.filter { matchesEndpoint($0, host: host) }
            if cachedSeriesByHostID[series.hostID] == nil, !matchingSamples.isEmpty {
                cachedSeriesByHostID[series.hostID] = matchingSamples
                // A failure-only row has no graph points. Only trust the
                // complete series if every probe used this endpoint.
                if matchingSamples.count == series.samples.count, matchingSamples.allSatisfy({ !$0.isSuccess }) {
                    matchingFailureOnlyHosts.insert(series.hostID)
                }
            }
        }
        var cachedRowsByHostID: [UUID: PingScopeIOSHostRowSnapshot] = [:]
        var cachedRowSamplesByHostID: [UUID: [PingResult]] = [:]
        for row in cachedRows {
            guard let host = hostsByID[row.hostID],
                  let savedHost = savedHostsByID[row.hostID] else { continue }
            let matchingSamples = row.samples.filter { matchesEndpoint($0, host: host) }
            if cachedRowSamplesByHostID[row.hostID] == nil, !matchingSamples.isEmpty {
                cachedRowSamplesByHostID[row.hostID] = matchingSamples
            }
            guard !staleLiveHostIDs.contains(row.hostID),
                  !matchingSamples.isEmpty || (row.hasMeasurements && matchingFailureOnlyHosts.contains(row.hostID)),
                  matchingSamples.count == row.samples.count,
                  // Focused cached rows display saved metadata, while their
                  // samples must all prove the effective probe endpoint.
                  row.endpointCaption == "\(host.method.displayName) \(host.address)"
                    || row.endpointCaption == "\(savedHost.method.displayName) \(savedHost.address)" else { continue }
            if cachedRowsByHostID[row.hostID] == nil { cachedRowsByHostID[row.hostID] = row }
        }
        let primaryHostID = rememberedPrimaryHostID.flatMap { candidate in
            hosts.contains { $0.id == candidate } ? candidate : nil
        } ?? hosts.first?.id
        let widgetHosts = hosts.map { host in
            WidgetHost(
                id: host.id,
                displayName: host.displayName,
                address: host.address,
                method: host.method,
                port: host.port,
                isPrimary: host.id == primaryHostID,
                displayColor: WidgetHostDisplayColor(
                    resolvedColor: ResolvedHostDisplayColor(hostID: host.id, displayColor: host.displayColor)
                )
            )
        }
        let health = hosts.map { host in
            if let live = liveByHostID[host.id] {
                return WidgetHostHealth(
                    hostID: host.id,
                    status: live.health.status,
                    latencyMilliseconds: live.health.latestResult?.latency?.milliseconds,
                    consecutiveFailureCount: live.health.consecutiveFailureCount,
                    failureReason: live.health.latestResult?.failureReason,
                    latestResultAt: live.health.latestResult?.timestamp
                )
            }
            if let row = cachedRowsByHostID[host.id] {
                let latestResult = (cachedSeriesByHostID[host.id] ?? row.samples)
                    .max { lhs, rhs in lhs.timestamp < rhs.timestamp }
                return WidgetHostHealth(
                    hostID: host.id,
                    status: row.status,
                    latencyMilliseconds: latestResult?.latency?.milliseconds,
                    consecutiveFailureCount: 0,
                    failureReason: latestResult?.failureReason,
                    latestResultAt: latestResult?.timestamp
                )
            }
            return WidgetHostHealth(
                hostID: host.id,
                status: .noData,
                latencyMilliseconds: nil,
                consecutiveFailureCount: 0,
                failureReason: nil,
                latestResultAt: nil
            )
        }
        let samplesByHostID = hosts.reduce(into: [UUID: [PingResult]]()) { result, host in
            var samplesByID: [UUID: PingResult] = [:]
            let cachedSamples = cachedSeriesByHostID[host.id] ?? cachedRowSamplesByHostID[host.id] ?? []
            for sample in cachedSamples where sample.hostID == host.id {
                samplesByID[sample.id] = sample
            }
            if let live = liveByHostID[host.id] {
                for sample in live.series.samples where sample.hostID == host.id {
                    samplesByID[sample.id] = sample
                }
            }
            result[host.id] = samplesByID.values.sorted(by: Self.sampleOrdering)
        }
        let recentSamples = includeRecentSamples
            ? fairSamples(hosts: hosts, samplesByHostID: samplesByHostID).map(WidgetSample.init(result:))
            : []
        return WidgetSnapshot(
            primaryHostID: primaryHostID,
            hosts: widgetHosts,
            health: health,
            recentSamples: recentSamples,
            networkStatus: networkStatus,
            generatedAt: generatedAt,
            monitoring: WidgetMonitoringContext(isActive: isMonitoringActive, scope: scope)
        )
    }

    private static func fairSamples(
        hosts: [HostConfig],
        samplesByHostID: [UUID: [PingResult]]
    ) -> [PingResult] {
        var positions = hosts.map { (samplesByHostID[$0.id]?.count ?? 0) - 1 }
        var selected: [PingResult] = []
        selected.reserveCapacity(transportSampleLimit)
        while selected.count < transportSampleLimit {
            var appendedInRound = false
            for index in hosts.indices where selected.count < transportSampleLimit {
                guard positions[index] >= 0,
                      let samples = samplesByHostID[hosts[index].id] else { continue }
                selected.append(samples[positions[index]])
                positions[index] -= 1
                appendedInRound = true
            }
            if !appendedInRound { break }
        }
        let hostOrder = Dictionary(uniqueKeysWithValues: hosts.enumerated().map { ($1.id, $0) })
        return selected.sorted { lhs, rhs in
            if lhs.timestamp != rhs.timestamp { return lhs.timestamp < rhs.timestamp }
            let lhsOrder = hostOrder[lhs.hostID] ?? .max
            let rhsOrder = hostOrder[rhs.hostID] ?? .max
            if lhsOrder != rhsOrder { return lhsOrder < rhsOrder }
            return lhs.id.uuidString < rhs.id.uuidString
        }
    }

    private static func sampleOrdering(_ lhs: PingResult, _ rhs: PingResult) -> Bool {
        if lhs.timestamp != rhs.timestamp { return lhs.timestamp < rhs.timestamp }
        return lhs.id.uuidString < rhs.id.uuidString
    }

    private static func matchesEndpoint(_ sample: PingResult, host: HostConfig) -> Bool {
        sample.hostID == host.id
            && sample.address == host.address
            && sample.methodRawValue == host.probeConfigurationMethodKey
            && sample.port == host.port
    }
}
