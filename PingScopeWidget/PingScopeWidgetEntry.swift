import PingScopeExtensionSupport
import WidgetKit

struct WidgetEntry: TimelineEntry {
    let date: Date
    let data: WidgetData?
    let snapshot: WidgetSnapshotData?
    let isStale: Bool

    var relevance: TimelineEntryRelevance? {
        guard !isStale, snapshot?.isMonitoringActive != false else { return nil }
        if let snapshot {
            guard !snapshot.hosts.isEmpty else { return nil }
            let hasIssues = snapshot.health.contains { $0.status == "degraded" || $0.status == "down" || $0.failureReason != nil }
            return TimelineEntryRelevance(
                score: hasIssues ? 100 : 50,
                duration: WidgetTimelineSchedule.staleInterval
            )
        }

        guard let rows = data?.hostResults, !rows.isEmpty else { return nil }

        // Higher relevance score for unhealthy hosts (promotes in Smart Stack)
        let hasIssues = rows.contains { !$0.result.isSuccess }
        return TimelineEntryRelevance(
            score: hasIssues ? 100 : 50,
            duration: WidgetFreshness.staleInterval
        )
    }

    var statusLabel: String {
        if isStale { return "Stale" }
        if let snapshot {
            if snapshot.hosts.isEmpty { return snapshot.pendingMeasurementLabel }
            return snapshot.statusLabel(at: date)
        }
        return data?.hostResults.isEmpty == false ? "Live" : "Waiting"
    }
}
