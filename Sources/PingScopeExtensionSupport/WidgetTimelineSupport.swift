import Foundation

public enum WidgetTimelineSchedule {
    public static let refreshInterval: TimeInterval = 10 * 60
    // WidgetKit commonly budgets refreshes across a 15–60 minute window. Keep
    // the deadline bounded without marking a live snapshot stale before the
    // system has had a normal opportunity to honor the app's reload request.
    public static let staleInterval: TimeInterval = 60 * 60
    public static let horizon: TimeInterval = 30 * 60

    public static func entryDates(
        now: Date,
        contentGeneratedAt: Date?,
        refreshInterval: TimeInterval = refreshInterval,
        staleInterval: TimeInterval = staleInterval,
        horizon: TimeInterval = horizon
    ) -> [Date] {
        let refreshInterval = max(60, refreshInterval)
        let horizon = max(refreshInterval, horizon)
        let end = now.addingTimeInterval(horizon)
        var dates = Set([now])
        var next = now.addingTimeInterval(refreshInterval)
        while next <= end {
            dates.insert(next)
            next = next.addingTimeInterval(refreshInterval)
        }
        // WidgetKit can defer a reload past the regular timeline. Include the
        // expiry even beyond the horizon so the last live entry cannot stick.
        if let contentGeneratedAt, contentGeneratedAt <= end {
            let staleDate = contentGeneratedAt.addingTimeInterval(staleInterval)
            if staleDate > now {
                dates.insert(staleDate)
            }
        }
        return dates.sorted()
    }

    public static func reloadDate(after entryDates: [Date]) -> Date {
        // A later expiry entry must not postpone the regular reload request.
        guard let first = entryDates.first, let last = entryDates.last else {
            return Date().addingTimeInterval(refreshInterval)
        }
        return min(last, first.addingTimeInterval(horizon)).addingTimeInterval(refreshInterval)
    }
}

public enum WidgetContentFreshness {
    public static let staleInterval = WidgetTimelineSchedule.staleInterval
    private static let clockSkewAllowance: TimeInterval = 60

    public static func isStale(contentGeneratedAt: Date?, at date: Date) -> Bool {
        // No content at all is stale, not live: first-run widgets must not
        // render a reassuring "Live" blank state forever.
        guard let contentGeneratedAt else { return true }
        let age = date.timeIntervalSince(contentGeneratedAt)
        return !(-clockSkewAllowance..<staleInterval).contains(age)
    }
}

public struct WidgetTimelineEntryMapping: Equatable, Sendable {
    public let date: Date
    public let isStale: Bool

    public init(date: Date, isStale: Bool) {
        self.date = date
        self.isStale = isStale
    }
}

public enum WidgetTimelineEntryMapper {
    public static func entries(
        now: Date,
        contentGeneratedAt: Date?
    ) -> [WidgetTimelineEntryMapping] {
        // A bad timestamp must not become live as the scheduled entries advance.
        let timestamp = WidgetContentFreshness.isStale(contentGeneratedAt: contentGeneratedAt, at: now)
            ? nil : contentGeneratedAt
        return WidgetTimelineSchedule.entryDates(
            now: now,
            contentGeneratedAt: timestamp
        ).map { date in
            WidgetTimelineEntryMapping(
                date: date,
                isStale: WidgetContentFreshness.isStale(
                    contentGeneratedAt: timestamp,
                    at: date
                )
            )
        }
    }
}

public enum WidgetRenderFamily: CaseIterable, Sendable {
    case small
    case medium
    case large
}

public struct WidgetFamilyRenderPolicy: Equatable, Sendable {
    public let showsSparkline: Bool
    public let showsStalenessMarker: Bool

    public static func forFamily(_ family: WidgetRenderFamily) -> Self {
        switch family {
        case .small:
            // The compact ring consumes the small family's usable plot area.
            return Self(showsSparkline: false, showsStalenessMarker: true)
        case .medium, .large:
            return Self(showsSparkline: true, showsStalenessMarker: true)
        }
    }
}
