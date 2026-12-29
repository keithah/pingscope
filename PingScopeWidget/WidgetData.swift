import Foundation
import PingScopeExtensionSupport

enum WidgetFreshness {
    static let staleInterval = WidgetTimelineSchedule.staleInterval
}

struct WidgetData: Codable, Equatable, Sendable {
    var version: Int
    var results: [SimplifiedPingResult]
    var hosts: [SimplifiedHost]
    var lastUpdate: Date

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

    struct SimplifiedPingResult: Codable, Equatable, Sendable {
        var hostID: UUID
        var latencyMS: Double?
        var isSuccess: Bool
        var timestamp: Date
    }

    struct SimplifiedHost: Codable, Equatable, Sendable {
        var id: UUID
        var name: String
        var address: String
    }

    // Older writers can omit a result or save results in a different order.
    // Match by identity before the views convert any shared latency to Int.
    var hostResults: [(host: SimplifiedHost, result: SimplifiedPingResult)] {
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

    static let placeholder = WidgetData(
        results: [],
        hosts: [],
        lastUpdate: Date()
    )

    var isStale: Bool {
        isStale(at: Date())
    }

    func isStale(at date: Date) -> Bool {
        WidgetContentFreshness.isStale(contentGeneratedAt: lastUpdate, at: date)
    }
}
