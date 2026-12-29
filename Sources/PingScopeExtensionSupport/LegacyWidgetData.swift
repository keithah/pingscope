import Foundation

/// Compatibility reader for the shared widgetData payload written by older releases.
public struct LegacyWidgetData: Codable, Equatable, Sendable {
    public let version: Int
    public let results: [SimplifiedPingResult]
    public let hosts: [SimplifiedHost]
    public let lastUpdate: Date

    init(
        version: Int = 1,
        results: [SimplifiedPingResult],
        hosts: [SimplifiedHost],
        lastUpdate: Date
    ) {
        self.version = version
        self.results = results
        self.hosts = hosts
        self.lastUpdate = lastUpdate
    }

    public struct SimplifiedPingResult: Codable, Equatable, Sendable {
        public let hostID: UUID
        public fileprivate(set) var latencyMS: Double?
        public let isSuccess: Bool
        public let timestamp: Date

        public var missingLatencyLabel: String { isSuccess ? "--" : "Timeout" }
    }

    public struct SimplifiedHost: Codable, Equatable, Sendable {
        public let id: UUID
        public let name: String
        public let address: String
    }

    // Older writers can omit a result or save results in a different order.
    // Match by identity before the views convert any shared latency to Int.
    public var hostResults: [(host: SimplifiedHost, result: SimplifiedPingResult)] {
        let latest = Dictionary(results.map { ($0.hostID, $0) }, uniquingKeysWith: {
            $0.timestamp > $1.timestamp ? $0 : $1
        })
        var seen = Set<UUID>()
        return hosts.compactMap { host in
            guard seen.insert(host.id).inserted, var result = latest[host.id] else { return nil }
            result.latencyMS = result.isSuccess
                ? result.latencyMS.flatMap(WidgetSnapshotData.sanitizedLatency)
                : nil
            return (host, result)
        }
    }

    public static let placeholder = LegacyWidgetData(
        results: [],
        hosts: [],
        lastUpdate: Date()
    )

    public var isStale: Bool {
        isStale(at: Date())
    }

    public func isStale(at date: Date) -> Bool {
        WidgetContentFreshness.isStale(contentGeneratedAt: lastUpdate, at: date)
    }
}
