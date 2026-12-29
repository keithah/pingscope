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
            let hasIssues = snapshot.health.contains { $0.status == "degraded" || $0.status == "down" || $0.failureReason != nil }
            return TimelineEntryRelevance(
                score: hasIssues ? 100 : 50,
                duration: WidgetTimelineSchedule.staleInterval
            )
        }

        guard let data else { return nil }

        // Higher relevance score for unhealthy hosts (promotes in Smart Stack)
        let hasIssues = data.results.contains { !$0.isSuccess }
        return TimelineEntryRelevance(
            score: hasIssues ? 100 : 50,
            duration: WidgetFreshness.staleInterval
        )
    }

    var statusLabel: String {
        if isStale { return "Stale" }
        return snapshot?.statusLabel(at: date) ?? "Live"
    }
}
