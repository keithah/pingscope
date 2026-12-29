import Foundation

public struct WidgetSnapshotData: Codable, Equatable, Sendable {
    public var version: Int
    public var primaryHostID: UUID?
    public var hosts: [Host]
    public var health: [HostHealth] {
        didSet { cachedHealthByHostID = Self.indexHealth(health) }
    }
    public var recentSamples: [Sample]
    public var networkStatus: String
    public var generatedAt: Date
    public var isMonitoringActive: Bool? { monitoring?.isActive }
    /// Mac and legacy snapshots omit monitoring context. Only an explicit
    /// stopped session can be labelled idle before the first result.
    public var pendingMeasurementLabel: String { isMonitoringActive == false ? "Idle" : "Waiting" }
    private var monitoring: Monitoring?
    private var cachedHealthByHostID: [UUID: HostHealth]

    private struct Monitoring: Codable, Equatable, Sendable {
        let isActive: Bool
        let scope: String?
    }

    private enum CodingKeys: String, CodingKey {
        case version
        case primaryHostID
        case hosts
        case health
        case recentSamples
        case networkStatus
        case generatedAt
        case monitoring
    }

    public struct Host: Codable, Equatable, Sendable {
        public var id: UUID
        public var displayName: String
        public var address: String
        public var method: String
        public var port: UInt16?
        public var isPrimary: Bool
        public var displayColor: DisplayColor?

        private enum CodingKeys: String, CodingKey {
            case id
            case displayName
            case address
            case method
            case port
            case isPrimary
            case displayColor
        }

        public init(from decoder: any Decoder) throws {
            // Tolerant by design: the writer is a separate target/version, so
            // a renamed or dropped non-essential field must not invalidate
            // the whole snapshot (the provider would otherwise fall back to
            // the frozen legacy blob forever). Only `id` is required.
            let container = try decoder.container(keyedBy: CodingKeys.self)
            id = try container.decode(UUID.self, forKey: .id)
            displayName = (try? container.decodeIfPresent(String.self, forKey: .displayName)) ?? nil ?? ""
            address = (try? container.decodeIfPresent(String.self, forKey: .address)) ?? nil ?? ""
            method = (try? container.decodeIfPresent(String.self, forKey: .method)) ?? nil ?? ""
            port = (try? container.decodeIfPresent(UInt16.self, forKey: .port)) ?? nil
            isPrimary = (try? container.decodeIfPresent(Bool.self, forKey: .isPrimary)) ?? nil ?? false
            displayColor = (try? container.decodeIfPresent(DisplayColor.self, forKey: .displayColor))?
                .validated
        }
    }

    public struct DisplayColor: Codable, Equatable, Sendable {
        public var light: RGB
        public var dark: RGB

        public init(light: RGB, dark: RGB) {
            self.light = light
            self.dark = dark
        }

        var validated: DisplayColor? {
            guard light.isValid, dark.isValid else { return nil }
            return self
        }
    }

    public struct RGB: Codable, Equatable, Sendable {
        public var red: Double
        public var green: Double
        public var blue: Double

        public init(red: Double, green: Double, blue: Double) {
            self.red = red
            self.green = green
            self.blue = blue
        }

        var isValid: Bool {
            red.isFinite && green.isFinite && blue.isFinite
                && (0...1).contains(red) && (0...1).contains(green) && (0...1).contains(blue)
        }
    }

    public struct HostHealth: Codable, Equatable, Sendable {
        public var hostID: UUID
        public var status: String
        public var latencyMilliseconds: Double?
        public var consecutiveFailureCount: Int
        public var failureReason: String?
        public var latestResultAt: Date?

        public var showsFailureRing: Bool {
            status == "down" || (latencyMilliseconds == nil &&
                (failureReason != nil || consecutiveFailureCount > 0 || latestResultAt != nil))
        }

        private enum CodingKeys: String, CodingKey {
            case hostID, status, latencyMilliseconds, consecutiveFailureCount, failureReason, latestResultAt
        }

        public init(hostID: UUID, status: String, latencyMilliseconds: Double?, consecutiveFailureCount: Int, failureReason: String?, latestResultAt: Date?) {
            self.hostID = hostID
            self.status = status
            self.latencyMilliseconds = latencyMilliseconds.flatMap(WidgetSnapshotData.sanitizedLatency)
            self.consecutiveFailureCount = consecutiveFailureCount
            self.failureReason = failureReason
            self.latestResultAt = latestResultAt
        }

        public init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            hostID = try container.decode(UUID.self, forKey: .hostID)
            status = (try? container.decodeIfPresent(String.self, forKey: .status)) ?? nil ?? ""
            latencyMilliseconds = ((try? container.decodeIfPresent(Double.self, forKey: .latencyMilliseconds)) ?? nil)
                .flatMap(WidgetSnapshotData.sanitizedLatency)
            consecutiveFailureCount = (try? container.decodeIfPresent(Int.self, forKey: .consecutiveFailureCount)) ?? nil ?? 0
            failureReason = (try? container.decodeIfPresent(String.self, forKey: .failureReason)) ?? nil
            latestResultAt = (try? container.decodeIfPresent(Date.self, forKey: .latestResultAt)) ?? nil
        }
    }

    public struct Sample: Codable, Equatable, Sendable {
        public var id: UUID
        public var hostID: UUID
        public var timestamp: Date
        public var latencyMilliseconds: Double?
        public var failureReason: String?

        private enum CodingKeys: String, CodingKey {
            case id, hostID, timestamp, latencyMilliseconds, failureReason
        }

        public init(id: UUID, hostID: UUID, timestamp: Date, latencyMilliseconds: Double?, failureReason: String?) {
            self.id = id
            self.hostID = hostID
            self.timestamp = timestamp
            self.latencyMilliseconds = latencyMilliseconds.flatMap(WidgetSnapshotData.sanitizedLatency)
            self.failureReason = failureReason
        }

        public init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            id = try container.decode(UUID.self, forKey: .id)
            hostID = try container.decode(UUID.self, forKey: .hostID)
            timestamp = try container.decode(Date.self, forKey: .timestamp)
            latencyMilliseconds = ((try? container.decodeIfPresent(Double.self, forKey: .latencyMilliseconds)) ?? nil)
                .flatMap(WidgetSnapshotData.sanitizedLatency)
            failureReason = (try? container.decodeIfPresent(String.self, forKey: .failureReason)) ?? nil
        }
    }

    /// Latencies in a shared-defaults blob are untrusted input to this
    /// process: keep them finite and in probe range so rendering code can
    /// convert them without trapping.
    public static func sanitizedLatency(_ value: Double) -> Double? {
        guard value.isFinite, value >= 0 else { return nil }
        return min(value, 3_600_000)
    }

    /// Decodes each element independently; one malformed host/sample/health
    /// row must not invalidate the rest of the snapshot.
    private struct LossyArray<Element: Decodable>: Decodable {
        let elements: [Element]
        let wasEmpty: Bool
        init(from decoder: any Decoder) throws {
            var container = try decoder.unkeyedContainer()
            wasEmpty = container.isAtEnd
            var elements: [Element] = []
            while !container.isAtEnd {
                if let element = try? container.decode(Element.self) {
                    elements.append(element)
                } else {
                    // Skip exactly one element to stay in sync. A failed
                    // Element decode may leave the index unmoved, so consume
                    // the raw JSON value with a flexible decoder.
                    guard (try? container.decode(FlexibleValue.self)) != nil else { break }
                }
            }
            self.elements = elements
        }

        /// Consumes any single JSON value (used only to skip a bad element).
        private enum FlexibleValue: Decodable {
            case scalar, array, object
            init(from decoder: any Decoder) throws {
                if let single = try? decoder.singleValueContainer() {
                    if single.decodeNil() { self = .scalar; return }
                    if (try? single.decode(Bool.self)) != nil { self = .scalar; return }
                    if (try? single.decode(Double.self)) != nil { self = .scalar; return }
                    if (try? single.decode(String.self)) != nil { self = .scalar; return }
                }
                if var nested = try? decoder.unkeyedContainer() {
                    while !nested.isAtEnd, (try? nested.decode(FlexibleValue.self)) != nil {}
                    self = .array
                    return
                }
                _ = try decoder.container(keyedBy: FlexibleKeys.self)
                self = .object
            }
            private struct FlexibleKeys: CodingKey {
                var stringValue: String
                var intValue: Int?
                init?(stringValue: String) { self.stringValue = stringValue }
                init?(intValue: Int) { stringValue = String(intValue); self.intValue = intValue }
            }
        }
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        // `version` is recorded for diagnostics but not gated on: tolerant
        // per-field decode above is the forward-compatibility mechanism, and
        // rejecting a newer blob would strand the widget on stale data.
        version = (try? container.decodeIfPresent(Int.self, forKey: .version)) ?? nil ?? 1
        primaryHostID = (try? container.decodeIfPresent(UUID.self, forKey: .primaryHostID)) ?? nil
        let decodedHosts = try container.decode(LossyArray<Host>.self, forKey: .hosts)
        // An explicit empty list is valid when no hosts are enabled. A missing,
        // malformed, or wholly rejected list must allow the legacy fallback.
        guard decodedHosts.wasEmpty || !decodedHosts.elements.isEmpty else {
            throw DecodingError.dataCorruptedError(
                forKey: .hosts,
                in: container,
                debugDescription: "The host list contains no valid hosts."
            )
        }
        var seenHostIDs = Set<UUID>()
        hosts = decodedHosts.elements.filter { seenHostIDs.insert($0.id).inserted }
        health = ((try? container.decodeIfPresent(LossyArray<HostHealth>.self, forKey: .health)) ?? nil)?.elements ?? []
        recentSamples = ((try? container.decodeIfPresent(LossyArray<Sample>.self, forKey: .recentSamples)) ?? nil)?.elements ?? []
        networkStatus = (try? container.decodeIfPresent(String.self, forKey: .networkStatus)) ?? nil ?? ""
        generatedAt = (try? container.decodeIfPresent(Date.self, forKey: .generatedAt)) ?? nil
            ?? Date(timeIntervalSince1970: 0)
        monitoring = try? container.decode(Monitoring.self, forKey: .monitoring)
        cachedHealthByHostID = Self.indexHealth(health)
    }

    private static func indexHealth(_ health: [HostHealth]) -> [UUID: HostHealth] {
        Dictionary(
            health.map { ($0.hostID, $0) },
            uniquingKeysWith: { _, latest in latest }
        )
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(version, forKey: .version)
        try container.encodeIfPresent(primaryHostID, forKey: .primaryHostID)
        try container.encode(hosts, forKey: .hosts)
        try container.encode(health, forKey: .health)
        try container.encode(recentSamples, forKey: .recentSamples)
        try container.encode(networkStatus, forKey: .networkStatus)
        try container.encode(generatedAt, forKey: .generatedAt)
        try container.encodeIfPresent(monitoring, forKey: .monitoring)
    }

    public var primaryHost: Host? {
        hosts.first { $0.id == primaryHostID } ?? hosts.first { $0.isPrimary } ?? hosts.first
    }

    public var primaryHealth: HostHealth? {
        guard let primaryHost else { return nil }
        return cachedHealthByHostID[primaryHost.id]
    }

    public var healthByHostID: [UUID: HostHealth] {
        cachedHealthByHostID
    }

    public var graphPresentation: WidgetMultiHostGraphPresentation {
        WidgetMultiHostGraphPresentation(
            hosts: hosts.map {
                WidgetGraphHost(
                    id: $0.id,
                    displayName: $0.displayName,
                    displayColor: $0.displayColor?.validated.map {
                        WidgetGraphDisplayColor(
                            light: WidgetGraphRGB(red: $0.light.red, green: $0.light.green, blue: $0.light.blue),
                            dark: WidgetGraphRGB(red: $0.dark.red, green: $0.dark.green, blue: $0.dark.blue)
                        )
                    }
                )
            },
            samples: recentSamples.map {
                WidgetGraphSample(
                    id: $0.id,
                    hostID: $0.hostID,
                    timestamp: $0.timestamp,
                    latencyMilliseconds: $0.latencyMilliseconds
                )
            },
            primaryHostID: primaryHost?.id
        )
    }

    public var isStale: Bool {
        isStale(at: Date())
    }

    public var statusLabel: String {
        statusLabel(at: Date())
    }

    public func isStale(at date: Date) -> Bool {
        WidgetContentFreshness.isStale(contentGeneratedAt: generatedAt, at: date)
    }

    public func statusLabel(at date: Date) -> String {
        if isStale(at: date) { return "Stale" }
        switch networkStatus {
        case "connected": return isMonitoringActive == false ? "Idle" : "Live"
        case "noInternet": return "No Internet"
        case "noIPAddress": return "No IP"
        case "notConnected": return "Offline"
        default: return "Unknown"
        }
    }
}
