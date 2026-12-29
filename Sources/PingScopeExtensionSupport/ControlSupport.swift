import Foundation

public enum PingScopeExtensionControlKind {
    public static let monitoring = "com.hadm.pingscope.monitoring-control"
    public static let status = "com.hadm.pingscope.status-control"
}

public struct PingScopeExtensionControlStateProjection: Sendable {
    public let isMonitoring: Bool
    public let statusText: String
    public let symbolName: String

    public init(isMonitoring: Bool, statusText: String, symbolName: String) {
        self.isMonitoring = isMonitoring
        self.statusText = statusText
        self.symbolName = symbolName
    }

    public static func load() -> Self {
        load(from: UserDefaults(suiteName: "group.com.hadm.pingscope"))
    }

    static func load(from defaults: UserDefaults?) -> Self {
        let data = defaults?.data(forKey: "PingScopeWidgetSnapshot")
        let snapshot = data.flatMap { data in
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            return try? decoder.decode(Snapshot.self, from: data)
        }
        // A days-old snapshot must not report "Monitoring On": require a
        // fresh generatedAt (same freshness window as widget staleness). A
        // timestamp in our future is not proof of a live monitoring session.
        let now = Date()
        let isFresh = snapshot?.generatedAt.map {
            Self.isSnapshotFresh(generatedAt: $0, now: now)
        } ?? false
        let monitoring = (snapshot?.monitoring?.isActive == true) && isFresh
        return .init(
            isMonitoring: monitoring,
            statusText: monitoring ? "Monitoring On" : "Monitoring Off",
            symbolName: monitoring ? "wave.3.right.circle.fill" : "wave.3.right.circle"
        )
    }

    static func isSnapshotFresh(generatedAt: Date, now: Date) -> Bool {
        generatedAt <= now && !WidgetContentFreshness.isStale(contentGeneratedAt: generatedAt, at: now)
    }

    private struct Snapshot: Decodable {
        let monitoring: Monitoring?
        let generatedAt: Date?
        struct Monitoring: Decodable { let isActive: Bool }
    }
}

public enum PingScopeExtensionIntentRequest: Codable, Sendable { case start; case stop }

public final class PingScopeExtensionIntentCommandStore: @unchecked Sendable {
    public init() {}
    public func enqueue(_ request: PingScopeExtensionIntentRequest) -> Bool {
        guard let defaults = UserDefaults(suiteName: "group.com.hadm.pingscope"),
              let data = try? JSONEncoder().encode(request) else { return false }
        defaults.set(data, forKey: "PingScope.iOS.pendingIntentCommand")
        return true
    }
}
