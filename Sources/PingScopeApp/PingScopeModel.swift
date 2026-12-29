import AppKit
import Combine
import Foundation
@preconcurrency import Network
import PingScopeCore
import PingScopeCloudSync
import PingScopeHistoryKit
import ServiceManagement
import WidgetKit
#if DEBUG
import os

private let snapshotPointsOfInterestLog = OSLog(
    subsystem: "tv.kodi.pingscope",
    category: .pointsOfInterest
)
#endif

typealias DisplayPresentationSampleFingerprint = PerHostSampleFingerprint

struct DisplayPresentationInputKey: Equatable {
    let visibleSamples: DisplayPresentationSampleFingerprint
    let selectedRange: TimeRange
    let includesAllHosts: Bool
    let primaryHost: HostConfig?
    let hosts: [HostConfig]
    let healthByHost: [UUID: HostHealth]
    let allHostVisibleSamples: [UUID: DisplayPresentationSampleFingerprint]?

    init(
        visibleSamples: [PingResult],
        selectedRange: TimeRange,
        includesAllHosts: Bool,
        primaryHost: HostConfig?,
        hosts: [HostConfig],
        healthByHost: [UUID: HostHealth],
        allHostVisibleSamples: [UUID: [PingResult]]?
    ) {
        self.visibleSamples = DisplayPresentationSampleFingerprint(samples: visibleSamples)
        self.selectedRange = selectedRange
        self.includesAllHosts = includesAllHosts
        self.primaryHost = primaryHost
        self.hosts = hosts
        self.healthByHost = healthByHost
        self.allHostVisibleSamples = allHostVisibleSamples?.mapValues { samples in
            DisplayPresentationSampleFingerprint(samples: samples)
        }
    }
}

@MainActor
final class DisplayPresentationRecomputeScheduler {
    private let delay: Duration
    private var task: Task<Void, Never>?
    private(set) var needsRecompute = false

    init(delay: Duration = .milliseconds(200)) {
        self.delay = delay
    }

    func schedule(_ operation: @escaping @MainActor () -> Void) {
        needsRecompute = true
        guard task == nil else { return }

        task = Task { [weak self] in
            guard let self else { return }
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }

            task = nil
            guard needsRecompute else { return }
            needsRecompute = false
            operation()
        }
    }

    func cancel() {
        task?.cancel()
        task = nil
        needsRecompute = false
    }
}

@MainActor
final class LiveDisplayModel: ObservableObject {
    @Published private(set) var snapshot: RuntimeSnapshot
    @Published private(set) var displayPresentation: PingScopeDisplayPresentation

    init(
        snapshot: RuntimeSnapshot = RuntimeSnapshot(
            hosts: HostConfig.defaultHosts(),
            primaryHostID: HostConfig.defaultInternet.id,
            healthByHost: [:],
            samplesByHost: [:]
        ),
        displayPresentation: PingScopeDisplayPresentation? = nil
    ) {
        self.snapshot = snapshot
        self.displayPresentation = displayPresentation ?? PingScopeDisplayPresentation()
    }

    func updateSnapshot(_ snapshot: RuntimeSnapshot) {
        self.snapshot = snapshot
    }

    func updateDisplayPresentation(_ displayPresentation: PingScopeDisplayPresentation) {
        self.displayPresentation = displayPresentation
    }
}

struct CloudHostUploadSnapshot: Equatable {
    let ids: Set<UUID>
    let hostsByID: [UUID: HostConfig]
    let deletedIDs: Set<UUID>
    let token: CloudSyncHostSnapshotOrder
}

/// Tracks the Mac model's queue-time CloudSync dedupe cache. A failed upload
/// keeps the attempted snapshot as the dedupe state and retries with bounded
/// exponential backoff, so unchanged runtime snapshots cannot create a retry
/// storm while transient CloudKit failures still recover. A new host state
/// queues immediately; accepted remote reconciliation stays authoritative.
struct CloudHostSyncCache {
    private(set) var latestIDs: Set<UUID>
    private(set) var latestHostsByID: [UUID: HostConfig]
    private(set) var latestUploadToken: CloudSyncHostSnapshotOrder?
    private var consecutiveFailures = 0
    private var retryAfter: ContinuousClock.Instant?
    private var pendingUploadModifiedAt: Date?
    private var pendingUploadOrderToken: CloudSyncHostSnapshotOrder?
    private var pendingEditIDs: Set<UUID> = []

    init(loadedIDs: Set<UUID>) {
        self.latestIDs = loadedIDs
        self.latestHostsByID = [:]
    }

    /// Seeds the cache with the configuration loaded at launch so the first
    /// runtime snapshot does not queue an upload that could race ahead of the
    /// coordinator's initial remote fetch. Real user edits still differ and
    /// upload; the service's account-aware initial upload covers synced hosts.
    init(loadedHosts: [HostConfig]) {
        let hostsByID = Dictionary(
            loadedHosts.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        self.latestIDs = Set(hostsByID.keys)
        self.latestHostsByID = hostsByID
    }

    func needsUpload(
        hostsByID: [UUID: HostConfig], retryEnabled: Bool = true, now: ContinuousClock.Instant = .now
    ) -> Bool {
        // Compare IDs as well as configurations: deleting the last host can
        // leave an empty configuration dictionary equal to the initial empty
        // one while latestIDs still tracks the loaded host whose deletion
        // must be queued.
        if hostsByID != latestHostsByID || Set(hostsByID.keys) != latestIDs {
            return true
        }
        guard retryEnabled, latestUploadToken == nil, let retryAfter else { return false }
        return now >= retryAfter
    }

    mutating func recordQueued(
        hosts: [HostConfig],
        token: CloudSyncHostSnapshotOrder = CloudSyncHostSnapshotOrder(),
        modifiedAt: Date = Date()
    ) -> CloudHostUploadSnapshot {
        let hostsByID = Dictionary(uniqueKeysWithValues: hosts.map { ($0.id, $0) })
        let ids = Set(hostsByID.keys)
        let stateChanged = hostsByID != latestHostsByID || ids != latestIDs
        let deleted = latestIDs.subtracting(ids)
        pendingEditIDs.subtract(deleted)
        for host in hosts where latestHostsByID[host.id] != host {
            pendingEditIDs.insert(host.id)
        }
        latestIDs = ids
        latestHostsByID = hostsByID
        latestUploadToken = token
        if stateChanged {
            consecutiveFailures = 0
            pendingUploadModifiedAt = modifiedAt
            pendingUploadOrderToken = token
        } else if pendingUploadModifiedAt == nil || pendingUploadOrderToken == nil {
            pendingUploadModifiedAt = modifiedAt
            pendingUploadOrderToken = token
        }
        retryAfter = nil
        return CloudHostUploadSnapshot(
            ids: ids,
            hostsByID: hostsByID,
            deletedIDs: deleted,
            token: token
        )
    }

    /// Queues an upload for `hosts`, reusing the original edit timestamp and
    /// order token when this is a backed-off retry of the same still-failed
    /// state. A stale retry therefore keeps its older LWW timestamp and
    /// monotonic token (so accepted remote edits stay protected) while a new
    /// local edit gets fresh metadata.
    mutating func prepareUpload(
        hosts: [HostConfig],
        now: Date = Date(),
        nextOrderToken: () -> CloudSyncHostSnapshotOrder = { CloudSyncHostSnapshotOrder() }
    ) -> (snapshot: CloudHostUploadSnapshot, modifiedAt: Date, orderToken: CloudSyncHostSnapshotOrder) {
        let hostsByID = Dictionary(uniqueKeysWithValues: hosts.map { ($0.id, $0) })
        let ids = Set(hostsByID.keys)
        let stateChanged = hostsByID != latestHostsByID || ids != latestIDs
        let modifiedAt: Date
        let orderToken: CloudSyncHostSnapshotOrder
        if !stateChanged,
           let pendingUploadModifiedAt,
           let pendingUploadOrderToken {
            modifiedAt = pendingUploadModifiedAt
            orderToken = pendingUploadOrderToken
        } else {
            modifiedAt = now
            orderToken = nextOrderToken()
        }
        let snapshot = recordQueued(
            hosts: hosts,
            token: orderToken,
            modifiedAt: modifiedAt
        )
        return (snapshot, modifiedAt, orderToken)
    }

    mutating func recordAccepted(hosts: [HostConfig]) {
        let hostsByID = Dictionary(uniqueKeysWithValues: hosts.map { ($0.id, $0) })
        // A remote merge replaces the baseline, but only supersedes edits to
        // hosts it changed or removed. Preserve the retry clock and original
        // upload order for local edits still present in the merged snapshot.
        pendingEditIDs = pendingEditIDs.filter { id in
            hostsByID[id] != nil && hostsByID[id] == latestHostsByID[id]
        }
        latestIDs = Set(hostsByID.keys)
        latestHostsByID = hostsByID
        guard pendingEditIDs.isEmpty else { return }
        latestUploadToken = nil
        consecutiveFailures = 0
        retryAfter = nil
        pendingUploadModifiedAt = nil
        pendingUploadOrderToken = nil
    }

    mutating func recordUploadFinished(
        _ snapshot: CloudHostUploadSnapshot,
        uploaded: Bool,
        now: ContinuousClock.Instant = .now
    ) {
        guard latestUploadToken == snapshot.token else { return }
        latestUploadToken = nil
        if uploaded {
            pendingEditIDs.removeAll()
            consecutiveFailures = 0
            retryAfter = nil
            pendingUploadModifiedAt = nil
            pendingUploadOrderToken = nil
        } else {
            consecutiveFailures += 1
            let exponent = min(consecutiveFailures - 1, 5)
            retryAfter = now.advanced(by: .seconds(min(60, 2 << exponent)))
        }
    }
}

@MainActor
final class PingScopeModel: NSObject, ObservableObject, NSWindowDelegate {
    nonisolated static let historyRetention = PingHistoryRetention.maximumDuration

    let liveDisplay: LiveDisplayModel
    var snapshot: RuntimeSnapshot { liveDisplay.snapshot }
    var displayPresentation: PingScopeDisplayPresentation { liveDisplay.displayPresentation }
    @Published private(set) var configuredHosts = HostConfig.defaultHosts()
    @Published private(set) var configuredPrimaryHostID: UUID? = HostConfig.defaultInternet.id

    var configuredPrimaryHost: HostConfig? {
        configuredHosts.first { $0.id == configuredPrimaryHostID } ?? HostConfig.preferredPrimary(in: configuredHosts)
    }

    @Published var selectedRange: TimeRange = .fiveMinutes {
        didSet {
            recomputeDisplayPresentation()
            refreshVisibleHistory()
        }
    }
    @Published var draftHostName = ""
    @Published var draftHostAddress = ""
    @Published var draftHostID = UUID() {
        didSet { draftNumberWarnings.removeAll() }
    }
    @Published var draftNumberWarnings: [String: String] = [:]
    @Published var draftNetworkTier: NetworkTier? {
        didSet {
            if draftNetworkTier != oldValue {
                draftPreservedForeignTierRawValue = nil
            }
        }
    }

    func applyDraftNetworkTier(_ tier: NetworkTier?) {
        // An explicit picker selection replaces any preserved foreign raw
        // tier even when the coerced fallback (Auto) value is unchanged.
        draftNetworkTier = tier
        draftPreservedForeignTierRawValue = nil
    }
    @Published var draftMethod: PingMethod = .https {
        didSet {
            if draftMethod != oldValue {
                draftPreservedForeignMethodRawValue = nil
                draftPreservedForeignPortWasNil = false
            }
        }
    }
    @Published var draftPort: Int = Int(PingMethod.https.defaultPort ?? 0) {
        didSet {
            if draftPort != oldValue {
                draftPreservedForeignPortWasNil = false
            }
        }
    }
    var draftPreservedForeignMethodRawValue: String?
    var draftPreservedForeignPortWasNil = false
    var draftPreservedForeignTierRawValue: String?
    var draftPreservedForeignNotificationsRawValue: String?
    @Published var draftIntervalMilliseconds: Double = 2_000
    @Published var draftTimeoutMilliseconds: Double = 2_000
    @Published var draftDegradedThresholdMilliseconds: Double = LatencyThresholds.defaults.degradedMilliseconds
    @Published var draftDownAfterFailures: Int = LatencyThresholds.defaults.downAfterFailures
    @Published var draftIsEnabled = true
    @Published var draftNotificationPolicy: HostNotificationPolicy = .inherit {
        didSet {
            if draftNotificationPolicy != oldValue {
                draftPreservedForeignNotificationsRawValue = nil
            }
        }
    }

    func applyDraftNotificationPolicy(_ policy: HostNotificationPolicy) {
        // An explicit picker selection replaces a preserved foreign raw
        // policy even when the coerced fallback (Inherit) value is unchanged.
        draftNotificationPolicy = policy
        draftPreservedForeignNotificationsRawValue = nil
    }
    @Published var draftDisplayColor: HostDisplayColor?
    @Published var draftTestResultText: String?
    @Published private(set) var isTestingDraftHost = false
    @Published var editingHostID: UUID?
    @Published var isCreatingHost = false
    /// Set only for a detected default-gateway draft; local-network probing is
    /// enabled when that draft is actually saved, not when merely shown.
    var pendingDraftEnablesLocalNetworkProbes = false
    // Endpoint values last loaded or applied by a detector for this draft.
    // Intentional edits must not become detector-owned on a later match.
    var detectedDraftEndpointBaseline: HostConfig?
    // A completed automatic observation can advance an untouched endpoint
    // after Save captures the draft, even when its saved values did not change.
    var completedAutomaticGatewayObservation: (id: UUID, hostID: UUID)?
    // Retain each matched host's evidence when later observations match a
    // different row. Recording prunes IDs outside the observed runtime hosts.
    var completedAutomaticStarlinkObservations: [UUID: UUID] = [:]
    @Published var showsAdvancedHostFields = false
    @Published private(set) var gatewayDetectionText: String?
    @Published var notificationRules: NotificationRuleSet {
        didSet {
            UITestingEnvironment.defaults.notificationRules = notificationRules
            scheduleNotificationRuleUpdate()
        }
    }
    @Published var enabledNetworkStatusAlerts: Set<NetworkConnectivityStatus> {
        didSet {
            UITestingEnvironment.defaults.enabledNetworkStatusAlerts = enabledNetworkStatusAlerts
        }
    }
    @Published var overlayVisible: Bool {
        didSet {
            UITestingEnvironment.defaults.overlayVisible = overlayVisible
        }
    }
    @Published var overlayAlwaysOnTop: Bool {
        didSet {
            UITestingEnvironment.defaults.overlayAlwaysOnTop = overlayAlwaysOnTop
        }
    }
    @Published var overlayOpacity: Double {
        didSet {
            UITestingEnvironment.defaults.overlayOpacity = overlayOpacity
        }
    }
    @Published var overlayCompactMode: Bool {
        didSet {
            UITestingEnvironment.defaults.overlayCompactMode = overlayCompactMode
            onPresentationChanged?()
        }
    }
    @Published var displayMode: PingScopeDisplayMode {
        didSet {
            UITestingEnvironment.defaults.pingScopeDisplayMode = displayMode
            onPresentationChanged?()
        }
    }
    @Published var overlayShowsAllHosts: Bool {
        didSet {
            UITestingEnvironment.defaults.overlayShowsAllHosts = overlayShowsAllHosts
            recomputeDisplayPresentation()
        }
    }
    @Published var popoverShowsAllHosts: Bool {
        didSet {
            UITestingEnvironment.defaults.popoverShowsAllHosts = popoverShowsAllHosts
            recomputeDisplayPresentation()
        }
    }
    @Published var overlayShowsLegend: Bool {
        didSet {
            UITestingEnvironment.defaults.overlayShowsLegend = overlayShowsLegend
            onPresentationChanged?()
        }
    }
    @Published var allowsLocalNetworkProbes: Bool {
        didSet {
            UITestingEnvironment.defaults.allowsLocalNetworkProbes = allowsLocalNetworkProbes
            scheduleLocalNetworkProbeUpdate()
        }
    }
    @Published var startsAtLogin: Bool {
        didSet {
            guard !isApplyingStartAtLoginChange else { return }
            UITestingEnvironment.defaults.startsAtLogin = startsAtLogin
            configureStartAtLogin(startsAtLogin)
        }
    }
    @Published private(set) var startAtLoginErrorText: String?
    @Published var widgetsEnabled: Bool {
        didSet {
            UITestingEnvironment.defaults.widgetSharingOptedIn = widgetsEnabled
            UITestingEnvironment.defaults.widgetsEnabled = widgetsEnabled
            if widgetsEnabled {
                publishWidgetSnapshot(snapshot)
            } else if !UITestingEnvironment.isActive {
                // Remove what was already written to the shared app-group
                // container, so opting out stops exposing data to the widget
                // rather than only stopping future publishes.
                let store = widgetSnapshotStore ?? WidgetSnapshotStore()
                widgetSnapshotStore = nil
                lastPublishedWidgetSnapshot = nil
                lastWidgetTimelineReloadAt = nil
                // Chain after any in-flight publish: an unstructured delete
                // racing the publish chain could be overwritten by a save
                // enqueued after it, resurrecting the opted-out snapshot.
                let publishTask = widgetSnapshotPublishTask
                widgetSnapshotPublishTask = Task { [weak self] in
                    await publishTask?.value
                    // Re-enabled in the meantime: don't delete the new snapshot.
                    guard await MainActor.run(body: { self?.widgetsEnabled != true }) else { return }
                    await store.delete()
                    WidgetCenter.shared.reloadAllTimelines()
                }
            }
        }
    }
    @Published private(set) var currentNetworkStatus: NetworkConnectivityStatus = .connected
    @Published private(set) var notificationPermissionState: NotificationPermissionState = .unknown
    @Published private(set) var notificationRequestMessage: String?
    @Published var historyExportHostID: UUID?
    @Published var historyExportRange: HistoryExportRangePreset = .default
    @Published var historyExportCustomValue = "1"
    @Published var historyExportCustomUnit: HistoryExportRangeUnit = .hours
    @Published private(set) var historyExportMessage: String?
    @Published private(set) var isExportingHistory = false
    @Published var historySurfaceHostID: UUID?
    @Published var historySurfaceRange = UITestingEnvironment.defaults.pingScopeMacHistoryRange {
        didSet { UITestingEnvironment.defaults.pingScopeMacHistoryRange = historySurfaceRange }
    }
    @Published var historySurfacePresentation: MacHistorySurfacePresentation?
    @Published var isLoadingHistorySurface = false
    @Published private(set) var diagnosticsMessage: String?
    @Published var isCloudSyncEnabled: Bool {
        didSet {
            guard !isApplyingCloudSyncActivationState else { return }
            cloudSyncDefaults.set(isCloudSyncEnabled, forKey: PingScopeCloudSyncPreference.enabledKey)
            configureCloudSync(isAutomaticLaunch: false)
        }
    }
    @Published private(set) var cloudSyncStatusText = "Off"
    @Published var overlayFrame: NSRect

    let presenter = DisplayStatePresenter()
    private let networkDiagnoser = NetworkPerspectiveDiagnoser()
    let runtime: PingRuntime
    private let hostTester: HostTester
    let gatewayEndpointResolver: DefaultGatewayEndpointResolver
    let gatewayDetector = DefaultGatewayDetector()
    private let gatewayDetectionOverride: (@Sendable () async -> HostConfig?)?
    private let gatewayResolutionOverride: (@Sendable (String) async -> HostConfig?)?
    let starlinkDetector = StarlinkDishDetector()
    private let notificationDispatcher: MacNotificationDispatcher
    private let notificationDeliveryObserver: (@Sendable () -> Void)?
    private let pathMonitor = NWPathMonitor()
    private let pathMonitorQueue = DispatchQueue(label: "com.pingscope.network-path")
    private let networkCaptureStore: NetworkCaptureSnapshotStore
    var widgetSnapshotStore: WidgetSnapshotStore?
    private var snapshotTask: Task<Void, Never>?
    private var alertTask: Task<Void, Never>?
    private var suppressedPermissionHostDownIDs: Set<UUID> = []
    private var admittedPermissionHostDownIDs: Set<UUID> = []
    private var permissionDelaySequenceLimit: UInt64 = 0
    private var networkTask: Task<Void, Never>?
    var endpointRefreshTask: Task<Void, Never>?
    private var historyTask: Task<Void, Never>?
    var historySurfaceTask: Task<Void, Never>?
    var historySurfaceLoadToken: UInt64 = 0
    private var overlayFramePersistTask: Task<Void, Never>?
    var widgetSnapshotPublishTask: Task<Void, Never>?
    private var cloudHostReservationTask: Task<Void, Never>?
    private var cloudHostUploadTask: Task<Void, Never>?
    var notificationRulesTask: Task<Void, Never>?
    var localNetworkProbeTask: Task<Void, Never>?
    private var draftTestTask: Task<Void, Never>?
    private var draftTestGeneration = 0
    private var isApplyingStartAtLoginChange = false
    private var isApplyingCloudSyncActivationState = false
    private var cloudSyncStatusTask: Task<Void, Never>?
    private var cloudSyncConfigurationGeneration: UInt64 = 0
    private let hostMutationCommits = HostMutationCommitQueue()
    private var lastHistoryKey: String?
    private let displayPresentationRecomputeScheduler = DisplayPresentationRecomputeScheduler()
    private var presentationVisibleHistorySamples: [PingResult] = []
    private var lastDisplayPresentationInputKey: DisplayPresentationInputKey?
    var lastPublishedWidgetSnapshot: WidgetSnapshot?
    var lastWidgetTimelineReloadAt: Date?
    let widgetPublishPolicy = WidgetSnapshotPublishPolicy()
    private let hostConfigPersistence: HostConfigPersistence
    private let cloudSyncService: PingScopeCloudSyncService?
    private let cloudSyncActivation: PingScopeCloudSyncActivationController?
    private let cloudSyncDefaults: UserDefaults
    private let acceptedHostReconciliationGate: @Sendable () async -> Void
    private let cloudHostUploadObserver: @Sendable ([HostConfig]) -> Void
    private var cloudHostSyncCache: CloudHostSyncCache
    var historySurfaceStore: (any PingHistoryStore)?
    var historySurfaceLoader: any MacHistorySurfaceLoading
    private var lastObservedGateway: String?
    private struct GatewayChange {
        let id = UUID()
        let previous: String
        let current: String
    }
    private var pendingGatewayChange: GatewayChange?
    private(set) var gatewayDeliveryTask: Task<Void, Never>?
    private var lastNetworkPathSignature: String?
    var onMenuStateChanged: ((MenuBarState) -> Void)?
    var onOverlayGraphClicked: (() -> Void)?
    var onPresentationChanged: (() -> Void)?

    override convenience init() {
        self.init(cloudSyncDefaultsSuiteName: nil)
    }

    init(
        cloudSyncDefaultsSuiteName: String?,
        runtimeOverride: PingRuntime? = nil,
        historyDatabaseURL: URL? = nil,
        acceptedHostReconciliationGate: @escaping @Sendable () async -> Void = {},
        cloudHostUploadObserver: @escaping @Sendable ([HostConfig]) -> Void = { _ in },
        gatewayDetectionOverride: (@Sendable () async -> HostConfig?)? = nil,
        gatewayResolutionOverride: (@Sendable (String) async -> HostConfig?)? = nil,
        notificationDispatcher: MacNotificationDispatcher? = nil,
        notificationDeliveryObserver: (@Sendable () -> Void)? = nil
    ) {
        let cloudSyncDefaults = cloudSyncDefaultsSuiteName.flatMap(UserDefaults.init(suiteName:)) ?? UITestingEnvironment.defaults
        let hostConfigPersistence = HostConfigPersistence(defaults: cloudSyncDefaults)
        let loadedHosts = hostConfigPersistence.loadInitialConfiguration { message in
            DebugLog.write(message)
        }
        self.liveDisplay = LiveDisplayModel(
            snapshot: RuntimeSnapshot(
                hosts: loadedHosts.hosts,
                primaryHostID: loadedHosts.primaryHostID ?? HostConfig.preferredPrimary(in: loadedHosts.hosts)?.id,
                healthByHost: [:],
                samplesByHost: [:]
            )
        )
        let hostStore = loadedHosts.makeHostStore()
        let probeFactory = DefaultProbeFactory()
        let networkCaptureStore = NetworkCaptureSnapshotStore()
        self.networkCaptureStore = networkCaptureStore
        let historyStore: (any PingHistoryStore)?
        let cloudSyncService: PingScopeCloudSyncService?
        do {
            let sqliteHistoryStore = try SQLiteHistoryStore(
                url: historyDatabaseURL ?? UITestingEnvironment.historyDatabaseURL(),
                retention: Self.historyRetention,
                logger: { message in
                    DebugLog.write(message)
                }
            )
            if UITestingEnvironment.isActive {
                // UI tests must never reach the developer's iCloud account.
                historyStore = NetworkCapturedHistoryStore(
                    destination: sqliteHistoryStore,
                    networkCaptureStore: networkCaptureStore
                )
                cloudSyncService = nil
            } else {
                let service = PingScopeCloudSyncService(
                    historyStore: sqliteHistoryStore,
                    hostStore: UserDefaultsSharedHostStore(defaults: cloudSyncDefaults, legacyPlatform: .macOS),
                    registrySuiteName: cloudSyncDefaultsSuiteName
                )
                sqliteHistoryStore.setRetentionPruneHandler(
                    shouldMirrorDeletions: {
                        let defaults = cloudSyncDefaultsSuiteName.flatMap(UserDefaults.init(suiteName:))
                            ?? UITestingEnvironment.defaults
                        return PingScopeCloudSyncPreference.isEnabled(in: defaults)
                    }
                ) { [weak service] _ in
                    await service?.schedulePendingSampleDeletionDrain()
                }
                historyStore = NetworkCapturedHistoryStore(
                    destination: CloudSyncingHistoryStore(destination: sqliteHistoryStore, service: service),
                    networkCaptureStore: networkCaptureStore
                )
                cloudSyncService = service
            }
        } catch {
            DebugLog.write("history store unavailable: \(error)")
            historyStore = nil
            cloudSyncService = nil
        }
        let allowsLocalNetworkProbes = UITestingEnvironment.defaults.allowsLocalNetworkProbes
        UITestingEnvironment.defaults.migrateNoisyNetworkStatusAlertDefaults()
        let notificationRules = UITestingEnvironment.defaults.notificationRules ?? NotificationRuleSet()
        self.runtime = runtimeOverride ?? PingRuntime(
            hostStore: hostStore,
            scheduler: MeasurementScheduler(probeFactory: probeFactory, logger: { message in
                DebugLog.write(message)
            }),
            historyStore: historyStore,
            allowsLocalNetworkProbes: allowsLocalNetworkProbes,
            notificationRules: notificationRules,
            logger: { message in
                DebugLog.write(message)
            }
        )
        self.historySurfaceStore = historyStore
        self.historySurfaceLoader = MacHistorySurfaceLoader()
        self.cloudSyncService = cloudSyncService
        self.cloudSyncActivation = cloudSyncService.map {
            PingScopeCloudSyncActivationController(
                service: $0,
                defaultsSuiteName: cloudSyncDefaultsSuiteName
            )
        }
        self.cloudSyncDefaults = cloudSyncDefaults
        self.acceptedHostReconciliationGate = acceptedHostReconciliationGate
        self.cloudHostUploadObserver = cloudHostUploadObserver
        self.notificationDispatcher = notificationDispatcher ?? MacNotificationDispatcher()
        self.notificationDeliveryObserver = notificationDeliveryObserver
        self.hostConfigPersistence = hostConfigPersistence
        self.hostTester = HostTester(probeFactory: probeFactory)
        self.gatewayEndpointResolver = DefaultGatewayEndpointResolver(probeFactory: probeFactory)
        self.gatewayDetectionOverride = gatewayDetectionOverride
        self.gatewayResolutionOverride = gatewayResolutionOverride
        self.notificationRules = notificationRules
        self.enabledNetworkStatusAlerts = UITestingEnvironment.defaults.enabledNetworkStatusAlerts
        self.overlayVisible = UITestingEnvironment.defaults.overlayVisible
        self.overlayAlwaysOnTop = UITestingEnvironment.defaults.overlayAlwaysOnTop
        self.overlayOpacity = UITestingEnvironment.defaults.overlayOpacity
        self.overlayCompactMode = UITestingEnvironment.defaults.overlayCompactMode
        self.displayMode = UITestingEnvironment.defaults.pingScopeDisplayMode
        self.overlayShowsAllHosts = UITestingEnvironment.defaults.overlayShowsAllHosts
        self.popoverShowsAllHosts = UITestingEnvironment.defaults.popoverShowsAllHosts
        self.overlayShowsLegend = UITestingEnvironment.defaults.overlayShowsLegend
        self.allowsLocalNetworkProbes = allowsLocalNetworkProbes
        self.startsAtLogin = UITestingEnvironment.defaults.startsAtLogin ?? (SMAppService.mainApp.status == .enabled)
        let widgetsEnabled = UITestingEnvironment.defaults.widgetSharingOptedIn == true && UITestingEnvironment.defaults.widgetsEnabled
        let needsWidgetStorePurge = !widgetsEnabled && UITestingEnvironment.defaults.widgetsEnabled
        if needsWidgetStorePurge {
            UITestingEnvironment.defaults.widgetsEnabled = false
        }
        self.widgetsEnabled = widgetsEnabled
        self.isCloudSyncEnabled = PingScopeCloudSyncPreference.isEnabled(in: cloudSyncDefaults)
        // Loaded hosts are an observation baseline, not a new local edit.
        // On enable, the service fetches remote state before publishing its
        // reconciled initial snapshot and recovering unacknowledged versions.
        self.cloudHostSyncCache = CloudHostSyncCache(loadedHosts: loadedHosts.hosts)
        self.overlayFrame = UITestingEnvironment.defaults.overlayFrame ?? Self.defaultOverlayFrame
        // The property defaults are factory hosts; the loaded configuration
        // must be installed before anything reads configuredHosts (Settings
        // list, CloudKit activation below) or it would act on phantom hosts
        // with fresh UUIDs until the first runtime snapshot lands.
        self.configuredHosts = loadedHosts.hosts
        self.configuredPrimaryHostID = loadedHosts.primaryHostID
            ?? HostConfig.preferredPrimary(in: loadedHosts.hosts)?.id
        super.init()
        if needsWidgetStorePurge, !UITestingEnvironment.isActive {
            // Pre-opt-in installs may already have a snapshot in the shared
            // container; the migration must remove it, not just flip the flag.
            // Later publishes wait for this purge before saving.
            // Chain it into the publish queue so a widget save enabled while
            // the purge is in flight waits for the delete instead of being
            // erased by it.
            let previousPublishTask = widgetSnapshotPublishTask
            widgetSnapshotPublishTask = Task {
                await previousPublishTask?.value
                await WidgetSnapshotStore().delete()
                WidgetCenter.shared.reloadAllTimelines()
            }
        }
        configureCloudSync(isAutomaticLaunch: true)
    }

    convenience init(runtimeForTesting runtime: PingRuntime) {
        self.init(cloudSyncDefaultsSuiteName: nil, runtimeOverride: runtime)
    }

    deinit {
        cloudSyncStatusTask?.cancel()
        alertTask?.cancel()
    }

    convenience init(
        historySurfaceStore: any PingHistoryStore,
        historySurfaceLoader: any MacHistorySurfaceLoading,
        configuredHosts: [HostConfig],
        primaryHostID: UUID?
    ) {
        self.init()
        self.historySurfaceStore = historySurfaceStore
        self.historySurfaceLoader = historySurfaceLoader
        self.configuredHosts = configuredHosts
        self.configuredPrimaryHostID = primaryHostID
    }

    func replaceConfiguredHostsForTesting(_ hosts: [HostConfig], primaryHostID: UUID?) {
        configuredHosts = hosts
        configuredPrimaryHostID = primaryHostID
    }

    var primaryHost: HostConfig? {
        snapshot.primaryHost
    }

    var primaryHealth: HostHealth {
        if let health = snapshot.primaryHealth {
            return health
        }
        return HostHealth(hostID: primaryHost?.id ?? UUID())
    }

    var menuBarState: MenuBarState {
        presenter.menuBarState(for: primaryHost, health: snapshot.primaryHealth)
    }

    var selectedRangeState: MenuBarState {
        if let visibleSampleState {
            return visibleSampleState
        }
        return presenter.rangeStatusState(for: primaryHost, health: snapshot.primaryHealth, range: selectedRange)
    }

    var selectedRangeStatusLabel: String {
        if let visibleSampleStatusLabel {
            return visibleSampleStatusLabel
        }
        return presenter.rangeStatusLabel(for: snapshot.primaryHealth, range: selectedRange)
    }

    private var visibleSampleState: MenuBarState? {
        guard let primaryHost,
              !hasCurrentLiveRangeResult,
              let latest = displayPresentation.visibleSamples.last else {
            return nil
        }
        var visibleHealth = HostHealth(hostID: primaryHost.id, thresholds: primaryHost.thresholds)
        visibleHealth.ingest(latest)
        return presenter.menuBarState(for: primaryHost, health: visibleHealth)
    }

    private var visibleSampleStatusLabel: String? {
        // Derive from the same state that drives the badge colour, so a
        // successful-but-slow sample can't read "Healthy" in degraded yellow.
        guard let state = visibleSampleState else { return nil }
        switch state.color {
        case .green: return "Healthy"
        case .yellow: return "Degraded"
        case .red: return "Failed"
        case .gray: return "No Data"
        }
    }

    private var hasCurrentLiveRangeResult: Bool {
        guard let latestResult = snapshot.primaryHealth?.latestResult else { return false }
        return latestResult.timestamp >= Date().addingTimeInterval(-selectedRange.duration)
    }

    var menuBarGlyphContent: MenuBarGlyphContent {
        presenter.menuBarGlyphContent(for: primaryHost, health: snapshot.primaryHealth)
    }

    var networkDiagnosis: NetworkPerspectiveDiagnosis {
        networkDiagnoser.diagnose(hosts: snapshot.hosts, healthByHost: snapshot.healthByHost, networkStatus: currentNetworkStatus)
    }

    var historyExportHost: HostConfig? {
        let selectedID = historyExportHostID ?? primaryHost?.id
        return snapshot.hosts.first { $0.id == selectedID } ?? primaryHost ?? snapshot.hosts.first
    }

    var diagnosticsLogURL: URL {
        DebugLog.fileURL
    }

    var appVersionText: String {
        let shortVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "Unknown"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "Unknown"
        return "\(shortVersion) (\(build))"
    }

    var bundleIdentifierText: String {
        Bundle.main.bundleIdentifier ?? "Unknown"
    }

    var widgetsStatusText: String {
        widgetsEnabled ? "Shared data enabled" : "Disabled"
    }
    var recentDiagnosticFailures: [PingResult] {
        newestFailures(limit: 8, in: displayPresentation.visibleSamples)
    }

    private func newestFailures(limit: Int, in samples: [PingResult]) -> [PingResult] {
        guard limit > 0 else { return [] }
        var failures: [PingResult] = []
        failures.reserveCapacity(limit)
        for sample in samples.reversed() where sample.failureReason != nil {
            failures.append(sample)
            if failures.count == limit {
                break
            }
        }
        return failures
    }

    var methodsForCurrentBuild: [PingMethod] {
        BuildFlavor.current.availableMethods
    }

    var draftHost: HostConfig {
        let host = HostConfig(
            id: draftHostID,
            displayName: draftHostName,
            address: draftHostAddress,
            tier: draftNetworkTier,
            method: draftMethod,
            port: draftMethod == .icmp ? nil : (UInt16(exactly: draftPort) ?? 0),
            interval: .milliseconds(draftIntervalMilliseconds),
            timeout: .milliseconds(draftTimeoutMilliseconds),
            thresholds: LatencyThresholds(
                degradedMilliseconds: draftDegradedThresholdMilliseconds,
                downAfterFailures: draftDownAfterFailures
            ),
            isEnabled: draftIsEnabled,
            notifications: draftNotificationPolicy,
            displayColor: draftDisplayColor
        )
        var preserved = host.preservingForeignRawValues(
            methodRawValue: draftPreservedForeignMethodRawValue,
            tierRawValue: draftPreservedForeignTierRawValue,
            notificationsRawValue: draftPreservedForeignNotificationsRawValue
        )
        if draftPreservedForeignPortWasNil {
            preserved.port = nil
        }
        return preserved
    }

    func start() {
        startRuntimeSubscriptions()
        Task { [runtime] in await runtime.start() }
        startNetworkMonitoring()
        startNetworkPathMonitoring()
        refreshNotificationPermission()
    }

    func startRuntimeSubscriptions() {
        snapshotTask?.cancel()
        snapshotTask = Task { [weak self] in
            guard let snapshots = await self?.runtime.snapshots() else { return }
            for await snapshot in snapshots {
                guard let self else { return }
                self.processRuntimeSnapshot(snapshot)
            }
        }
        // Alerts arrive on their own non-conflating stream: the snapshot stream
        // above deliberately drops intermediate states when the main actor is
        // busy, which would silently and permanently lose one-shot alerts.
        alertTask?.cancel()
        alertTask = Task { [weak self, runtime, notificationDispatcher, notificationDeliveryObserver] in
            let events = await runtime.alerts()
            let receipts = MacOutageReceipts()
            for await event in events {
                guard self != nil else { return }
                guard self?.notificationRules.isEnabled == true else { continue }
                // Await here so an open permission prompt uses the runtime's
                // bounded alert stream instead of creating a task per event.
                // Neither the wait nor its validator retains the model.
                // The core knows which events it published. Only the
                // dispatcher knows whether the system accepted an outage.
                let buffered = event.sequence > 0 && event.sequence <= (self?.permissionDelaySequenceLimit ?? 0)
                let tickets = receipts.begin(
                    event, admittedDuringPrompt: buffered ? (self?.admittedPermissionHostDownIDs ?? []) : []
                )
                let authorized = await notificationDispatcher.deliver(
                    event.decisions,
                    hosts: event.hosts,
                    waitForPendingAuthorization: event.decisions.contains(where: Self.isHostScopedAlert),
                    onAccepted: { [weak self, weak receipts] decision in
                        guard let recovery = await receipts?.accept(decision, tickets: tickets) else { return }
                        // The timed-out add task may already be cancelled.
                        Task { @MainActor [weak self, weak receipts] in
                            let current = await runtime.currentSnapshot()
                            guard let self, let receipts,
                                  receipts.consumeDeferred(recovery, tickets: tickets),
                                  self.recoveryStillApplies(recovery, original: event.hosts, current: current)
                            else { return }
                            await notificationDispatcher.deliver(
                                recovery, hosts: current.hosts, waitForPendingAuthorization: false
                            )
                        }
                    }
                ) { [weak self, runtime] alerts, waited in
                    let latestSequence = waited ? await runtime.latestAlertSequence : nil
                    let needsValidation = await self?.needsPermissionDelayValidation(
                        sequence: event.sequence,
                        latestSequence: latestSequence
                    ) ?? false
                    let current = needsValidation ? await runtime.currentSnapshot() : nil
                    return await self?.validatedRuntimeAlerts(alerts, current: current, receipts: receipts) ?? []
                }
                if !authorized { receipts.discardRecoveries(event.decisions) }
                notificationDeliveryObserver?()
            }
        }
    }

    private func processRuntimeSnapshot(_ snapshot: RuntimeSnapshot) {
        #if DEBUG
        let signpostID = OSSignpostID(log: snapshotPointsOfInterestLog)
        os_signpost(
            .begin,
            log: snapshotPointsOfInterestLog,
            name: "PingScopeModel.processSnapshot",
            signpostID: signpostID
        )
        defer {
            os_signpost(
                .end,
                log: snapshotPointsOfInterestLog,
                name: "PingScopeModel.processSnapshot",
                signpostID: signpostID
            )
        }
        #endif
        liveDisplay.updateSnapshot(snapshot)
        updateConfiguredHostsIfNeeded(snapshot)
        scheduleDisplayPresentationRecompute()
        persistHostState(snapshot)
        onMenuStateChanged?(menuBarState)
        ensureLocalNetworkProbesForSelectedLocalHost(snapshot)
        refreshVisibleHistoryIfNeeded()
        if widgetsEnabled == true {
            publishWidgetSnapshot(snapshot)
        }
    }

    func stop() {
        cancelModelTasks()
        Task { await runtime.stop() }
    }

    /// Termination-path stop: awaits the runtime shutdown (including the history
    /// write-buffer flush) instead of firing it into a task the process exit
    /// would abandon, so buffered samples reach SQLite before quit.
    func stopAndFlush() async {
        // Flush a pending debounced overlay frame before cancelling tasks,
        // so quitting within 250ms of a drag does not lose the final position.
        overlayFramePersistTask?.cancel()
        overlayFramePersistTask = nil
        UITestingEnvironment.defaults.overlayFrame = overlayFrame
        cancelModelTasks()
        // The last host commit can enqueue a new local edit reservation.
        // Wait for both in order, without waiting for any network uploads.
        await hostMutationCommits.waitForIdle()
        await cloudHostReservationTask?.value
        await runtime.stop()
    }

    private func cancelModelTasks() {
        cloudSyncStatusTask?.cancel()
        clearGatewayObservations()
        snapshotTask?.cancel()
        alertTask?.cancel()
        networkTask?.cancel()
        endpointRefreshTask?.cancel()
        historyTask?.cancel()
        historySurfaceLoadToken += 1
        historySurfaceTask?.cancel()
        historySurfaceTask = nil
        isLoadingHistorySurface = false
        displayPresentationRecomputeScheduler.cancel()
        overlayFramePersistTask?.cancel()
        notificationRulesTask?.cancel()
        localNetworkProbeTask?.cancel()
        draftTestTask?.cancel()
        pathMonitor.cancel()
    }

    func applyCadenceInputs(_ inputs: CadenceInputs) async {
        await runtime.setCadenceInputs(inputs)
    }

    func pauseMeasurementsForSleep() {
        Task { await runtime.stopMeasurements() }
    }

    func resumeMeasurementsAfterSystemChange() {
        startNetworkMonitoring()
        Task { await runtime.restartScheduler() }
        refreshNetworkEndpoints(removeMissingStarlink: true, retryDelays: [.seconds(1), .seconds(3)])
    }

    func selectHost(_ id: UUID) {
        performUserHostMutation { runtime in
            await runtime.selectPrimaryHost(id)
        }
        lastHistoryKey = nil
    }

    func selectHostForEditing(_ id: UUID) {
        guard let host = snapshot.hosts.first(where: { $0.id == id }) else { return }
        loadDraft(from: host)
    }

    func setPingInterval(_ interval: Duration, for hostID: UUID) {
        guard interval >= .milliseconds(250),
              var host = snapshot.hosts.first(where: { $0.id == hostID }) else {
            return
        }
        host.interval = interval
        let updatedHost = host
        performUserHostMutation { runtime in
            await runtime.upsertHost(updatedHost)
        }
    }

    func beginAddingHost() {
        clearDraftHost()
        isCreatingHost = true
    }

    private static func reconcileDetectedEndpoint(
        of committed: inout HostConfig,
        saved: HostConfig,
        baseline: HostConfig,
        current: HostConfig
    ) {
        if saved.address == baseline.address {
            committed.address = current.address
        }
        // Preserve the user's method and port together if either changed.
        guard saved.probeConfigurationMethodKey == baseline.probeConfigurationMethodKey,
              (saved.port ?? saved.method.defaultPort ?? 0) == (baseline.port ?? baseline.method.defaultPort ?? 0) else {
            return
        }
        committed.method = current.method
        committed.port = current.port
    }

    func addDraftHost() {
        guard draftNumberWarnings.isEmpty else { return }
        var host = draftHost
        guard host.validationErrors.isEmpty else { return }
        host.displayName = host.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        host.address = host.address.trimmingCharacters(in: .whitespacesAndNewlines)
        let savedHost = host
        // Capture detector ownership before clearing the editor. An automatic
        // insertion may still be queued, including one enqueued before this
        // manual draft was opened.
        let gatewayDraft = pendingDetectedGatewayDraftBaseline
        let gatewayEndpointBaseline = managedGatewayDraftEndpointBaseline
        let gatewayObservationID = completedAutomaticGatewayObservation?.id
        // Starlink can match a loaded non-Starlink row by name or endpoint.
        // The completed observation's host ID, not the draft method, qualifies it.
        let starlinkEndpointBaseline: HostConfig? = detectedDraftEndpointBaseline.flatMap { baseline in
            baseline.id == savedHost.id && baseline.id == editingHostID ? baseline : nil
        }
        let starlinkObservationID = starlinkEndpointBaseline.flatMap {
            completedAutomaticStarlinkObservations[$0.id]
        }
        if pendingDraftEnablesLocalNetworkProbes && savedHost.requiresLocalNetworkPermission {
            allowsLocalNetworkProbes = true
        }
        // A pending gateway's identity is resolved in the commit queue; do not
        // expose a temporary second identity through configuredHosts meanwhile.
        if gatewayDraft == nil {
            applyHostOptimistically(savedHost)
        }
        clearDraftHost()
        performUserHostMutation { [weak self] runtime in
            var committedHost = savedHost
            if let gatewayEndpointBaseline,
               let gateway = await runtime.currentSnapshot().hosts.first(where: \.isManagedDefaultGateway) {
                let observation = self?.completedAutomaticGatewayObservation
                let resolvesPendingIdentity = gatewayDraft != nil && gateway.id != gatewayEndpointBaseline.id
                let hasNewAutomaticObservation = gateway.id == gatewayEndpointBaseline.id
                    && observation?.hostID == gateway.id
                    && observation?.id != gatewayObservationID
                // A same-ID saved gateway can predate a manual detection.
                // Only an automatic observation completed after Save may
                // replace that draft's untouched endpoint with the current one.
                if resolvesPendingIdentity || hasNewAutomaticObservation {
                    committedHost.id = gateway.id
                    Self.reconcileDetectedEndpoint(
                        of: &committedHost, saved: savedHost, baseline: gatewayEndpointBaseline, current: gateway
                    )
                    if savedHost.tier == gatewayEndpointBaseline.tier,
                       savedHost.preservedForeignTierRawValue == gatewayEndpointBaseline.preservedForeignTierRawValue {
                        committedHost.tier = gateway.tier
                    }
                }
            }
            if let starlinkEndpointBaseline,
               committedHost.id == starlinkEndpointBaseline.id,
               let observationID = self?.completedAutomaticStarlinkObservations[starlinkEndpointBaseline.id],
               observationID != starlinkObservationID,
               let current = await runtime.currentSnapshot().hosts.first(where: { $0.id == starlinkEndpointBaseline.id }) {
                Self.reconcileDetectedEndpoint(
                    of: &committedHost, saved: savedHost, baseline: starlinkEndpointBaseline, current: current
                )
            }
            await runtime.upsertHost(committedHost)
        }
    }

    func clearDraftHost() {
        detectedDraftEndpointBaseline = nil
        editingHostID = nil
        isCreatingHost = false
        pendingDraftEnablesLocalNetworkProbes = false
        showsAdvancedHostFields = false
        draftHostID = UUID()
        draftHostName = ""
        draftHostAddress = ""
        draftNetworkTier = nil
        draftPreservedForeignMethodRawValue = nil
        draftPreservedForeignPortWasNil = false
        draftPreservedForeignTierRawValue = nil
        draftPreservedForeignNotificationsRawValue = nil
        draftMethod = .https
        draftPort = Int(PingMethod.https.defaultPort ?? 0)
        draftIntervalMilliseconds = 2_000
        draftTimeoutMilliseconds = 2_000
        draftDegradedThresholdMilliseconds = LatencyThresholds.defaults.degradedMilliseconds
        draftDownAfterFailures = LatencyThresholds.defaults.downAfterFailures
        draftIsEnabled = true
        draftNotificationPolicy = .inherit
        draftDisplayColor = nil
        invalidateDraftTest()
    }

    /// Cancels any in-flight draft test and bumps its generation so a late
    /// result cannot publish into a different draft (or clear the testing
    /// flag of a test the user never started for the current draft).
    func invalidateDraftTest() {
        draftTestTask?.cancel()
        draftTestGeneration += 1
        isTestingDraftHost = false
        draftTestResultText = nil
    }

    func applyDraftMethod(_ method: PingMethod) {
        invalidateDraftTest()
        draftPreservedForeignMethodRawValue = nil
        draftPreservedForeignPortWasNil = false
        draftMethod = method
        draftPort = Int(method.defaultPort ?? 0)
    }

    func useStarlinkDishPreset() {
        invalidateDraftTest()
        loadDraft(from: .defaultStarlinkDish)
        draftHostID = UUID()
        editingHostID = nil
        isCreatingHost = true
    }

    func testDraftHost() {
        guard draftNumberWarnings.isEmpty else { return }
        let host = draftHost
        guard host.validationErrors.isEmpty else {
            draftTestResultText = "Fix host settings before testing"
            return
        }

        invalidateDraftTest()
        let generation = draftTestGeneration
        isTestingDraftHost = true
        draftTestTask = Task { [hostTester] in
            let result = await hostTester.test(host)
            await MainActor.run {
                guard generation == self.draftTestGeneration, !Task.isCancelled else { return }
                self.isTestingDraftHost = false
                if let latency = result.latency {
                    self.draftTestResultText = "\(Int(latency.milliseconds.rounded()))ms"
                } else {
                    // `.unknown` covers failures whose detail lives in the
                    // probe note (e.g. "HTTP 500 response"); without it Test
                    // Host showed a bare "Failed: No response" even though the
                    // server answered. Transport failures keep their mapping.
                    let detail: String
                    let showsNote = result.failureReason == .unknown
                        || result.failureReason == .httpError
                        || result.failureReason == .nonHTTPResponse
                    if showsNote,
                       let note = result.metadata.note,
                       !note.isEmpty {
                        detail = note
                    } else {
                        detail = result.failureReason?.userMessage ?? "No response"
                    }
                    self.draftTestResultText = "Failed: \(detail)"
                }
            }
        }
    }

    func deleteHost(_ id: UUID) {
        // If the deleted host is open in the editor, close the editor and
        // reset the draft: otherwise Save would upsert the draft and
        // silently recreate the host that was just deleted.
        if editingHostID == id {
            clearDraftHost()
        }
        performUserHostMutation { runtime in
            await runtime.deleteHost(id)
        }
    }

    func resetToDefaults() {
        clearGatewayObservations()
        // Reset replaces the host list: a draft editing an existing host would
        // otherwise stay open and Save would recreate the removed host under
        // its old ID. Keep an unsaved new-host draft (editingHostID == nil).
        if editingHostID != nil {
            clearDraftHost()
        }
        notificationRules = NotificationRuleSet()
        enabledNetworkStatusAlerts = NetworkConnectivityStatus.defaultAlertStatuses
        performUserHostMutation { runtime in
            await runtime.reset()
        }
    }

    func setPrimaryHost(_ id: UUID) {
        selectHost(id)
    }

    func setAlertType(_ type: AlertType, enabled: Bool) {
        if enabled {
            notificationRules.alertTypes.insert(type)
        } else {
            notificationRules.alertTypes.remove(type)
        }
    }

    func setNotificationsEnabled(_ isEnabled: Bool) {
        notificationRules.isEnabled = isEnabled
        guard isEnabled else { return }
        requestNotificationPermission()
    }

    func refreshNotificationPermission() {
        Task { @MainActor [weak self, notificationDispatcher] in
            let state = await notificationDispatcher.refreshedPermissionState()
            guard let self, notificationPermissionState != .requesting else { return }
            applyNotificationSettings(state)
            // One prompt at launch when alerts are enabled but permission was
            // never determined — delivery itself is check-only, so without
            // this fresh installs would silently never notify.
            if state == .notDetermined, notificationPermissionState == .notDetermined,
               notificationRules.isEnabled,
               !UITestingEnvironment.isActive {
                requestNotificationPermission()
            }
        }
    }

    private func applyNotificationSettings(_ state: NotificationPermissionState, testSent: Bool = false) {
        if state.isIndeterminate {
            if testSent && !MacNotificationDispatcher.isAuthorized(notificationPermissionState) {
                notificationPermissionState = .authorized
            } else if notificationPermissionState.isIndeterminate {
                notificationPermissionState = state
            }
            return
        }
        notificationPermissionState = state
    }

    private func finishNotificationRequest(_ state: NotificationPermissionState) {
        // After the deadline, allow Settings to recheck the permission even
        // if macOS never calls back. The dispatcher still owns the open sheet.
        notificationPermissionState = state == .requesting ? .unknown : state
        switch state {
        case .authorized, .provisional: notificationRequestMessage = "Permission allowed"
        case .denied: notificationRequestMessage = "Permission was not granted"
        case .requesting: notificationRequestMessage = "Waiting for a response from macOS"
        default: notificationRequestMessage = "Could not confirm permission. Check System Settings."
        }
    }

    func requestNotificationPermission() {
        // .unknown (a future/unmapped authorization status) still benefits
        // from a request: requestAuthorization returns the current grant and
        // refreshes the state. .denied is excluded — it needs System
        // Settings, which the settings button opens.
        guard notificationPermissionState == .notDetermined
            || notificationPermissionState == .unknown else { return }
        notificationPermissionState = .requesting
        notificationRequestMessage = nil
        Task { @MainActor [weak self, notificationDispatcher] in
            let state = await notificationDispatcher.requestAuthorizationState()
            self?.finishNotificationRequest(state)
            if state == .requesting {
                await notificationDispatcher.observePendingAuthorization { [weak self] answer in
                    Task { @MainActor [weak self] in self?.finishNotificationRequest(answer) }
                }
            }
        }
    }

    func sendTestNotification() {
        notificationRequestMessage = "Scheduling test..."
        Task { @MainActor [weak self, notificationDispatcher] in
            let outcome = await notificationDispatcher.sendTestNotification()
            let state = await notificationDispatcher.refreshedPermissionState()
            self?.applyNotificationSettings(state, testSent: outcome == .delivered)
            self?.notificationRequestMessage = switch outcome {
            case .delivered: "Test notification scheduled"
            case .unconfirmed: "macOS hasn't confirmed the test notification yet."
            case .suppressed, .retry: "Could not schedule test notification"
            }
        }
    }

    func openNotificationSettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=com.hadm.pingscope") else { return }
        NSWorkspace.shared.open(url)
    }

    func clearDiagnosticsLog() {
        DebugLog.clear()
        diagnosticsMessage = "Cleared debug log"
    }

    func setDiagnosticsMessage(_ message: String?) {
        diagnosticsMessage = message
    }

    func exportHistory(format: HistoryExportFormat) {
        guard let host = historyExportHost else {
            historyExportMessage = "No host selected"
            return
        }
        guard let duration = historyExportRange.resolvedDuration(
            customValue: historyExportCustomValue,
            customUnit: historyExportCustomUnit
        ) else {
            historyExportMessage = "Enter a valid export range"
            return
        }

        let panel = NSSavePanel()
        panel.title = "Export PingScope History"
        let rangeName = historyExportRange.filenameComponent(
            customValue: historyExportCustomValue,
            customUnit: historyExportCustomUnit
        )
        panel.nameFieldStringValue = "\(Self.safeFilename(host.displayName))-\(rangeName).\(format.fileExtension)"
        panel.allowedContentTypes = [format.contentType]
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }

        isExportingHistory = true
        historyExportMessage = "Exporting..."
        Task {
            do {
                let sampleCount = try await runtime.exportHistory(
                    host: host,
                    since: Date().addingTimeInterval(-duration),
                    format: format,
                    to: url
                )
                await MainActor.run {
                    self.isExportingHistory = false
                    self.historyExportMessage = "Exported \(sampleCount) samples"
                }
            } catch {
                DebugLog.write("history export failed error=\(error.localizedDescription)")
                await MainActor.run {
                    self.isExportingHistory = false
                    self.historyExportMessage = Self.historyExportFailureMessage(for: error)
                }
            }
        }
    }

    private static func historyExportFailureMessage(for error: Error) -> String {
        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain {
            switch nsError.code {
            case NSFileWriteNoPermissionError, NSFileReadNoPermissionError:
                return "Export failed: permission denied"
            case NSFileWriteOutOfSpaceError:
                return "Export failed: disk is full"
            default:
                break
            }
        }
        let message = nsError.localizedDescription
        return message.isEmpty ? "Export failed" : "Export failed: \(message)"
    }

    func setNetworkStatusAlert(_ status: NetworkConnectivityStatus, enabled: Bool) {
        if enabled {
            enabledNetworkStatusAlerts.insert(status)
        } else {
            enabledNetworkStatusAlerts.remove(status)
        }
    }

    func addDefaultGatewayHost() {
        gatewayDetectionText = "Detecting..."
        let detectionOverride = gatewayDetectionOverride
        let resolutionOverride = gatewayResolutionOverride
        Task { [gatewayDetector, gatewayEndpointResolver, detectionOverride, resolutionOverride] in
            let host: HostConfig?
            if let detectionOverride {
                host = await detectionOverride()
            } else {
                host = await gatewayDetector.detect()
            }
            let resolvedHost = if let host {
                if let resolutionOverride {
                    await resolutionOverride(host.address)
                } else {
                    await gatewayEndpointResolver.resolve(address: host.address)
                }
            } else {
                Optional<HostConfig>.none
            }
            await MainActor.run { self.presentDetectedGatewayDraft(resolvedHost) }
        }
    }

    func presentDetectedGatewayDraft(_ resolvedHost: HostConfig?) {
        guard let host = resolvedHost else {
            self.gatewayDetectionText = "No default gateway found"
            return
        }
        // Repeated detections have fresh UUIDs; the open detector-owned draft
        // is also a match even before it appears in the saved host snapshot.
        let existingHost = snapshot.hosts.first { $0.displayName == host.displayName }
            ?? snapshot.hosts.first {
                $0.address == host.address && $0.port == host.port
                    && $0.probeConfigurationMethodKey == host.probeConfigurationMethodKey
            }
            ?? pendingDetectedGatewayDraftBaseline
        var gatewayHost = existingHost ?? host
        gatewayHost.address = host.address
        // Manual detection can suggest an address but cannot translate a
        // protocol or tier from a newer build. Preserve its associated port.
        if gatewayHost.hasSupportedMethod {
            gatewayHost.method = host.method
            gatewayHost.port = host.port
        }
        if gatewayHost.preservedForeignTierRawValue == nil {
            gatewayHost.tier = host.tier
        }
        // Draft-only: the editor's Save adds the host, Cancel truly
        // cancels (previously the host was upserted immediately and
        // Cancel could not undo it). Don't clobber an unrelated
        // in-progress edit — or a new-host draft in progress
        // (isCreatingHost with no editingHostID) — with the detected
        // draft, and don't enable local-network probing unless the
        // draft is actually shown. In the blocked case the detected
        // draft is discarded, so the status text must say why no
        // editor opened — "<address> detected" alone reads like the
        // action succeeded.
        if (self.editingHostID == nil && !self.isCreatingHost)
            || self.editingHostID == gatewayHost.id
            || pendingDetectedGatewayDraftBaseline?.id == gatewayHost.id {
            if let existingHost, draftHostID == existingHost.id {
                updateDetectedHostDraftEndpoint(from: gatewayHost, replacing: existingHost)
                pendingDraftEnablesLocalNetworkProbes = true
            } else {
                self.loadDraft(from: gatewayHost, isNew: existingHost == nil, enablesLocalNetworkProbesOnSave: true)
            }
            self.gatewayDetectionText = "\(gatewayHost.address) detected — review and save the host"
        } else {
            self.gatewayDetectionText = "\(gatewayHost.address) detected — save or cancel the open editor first"
        }
    }

    func windowDidMove(_ notification: Notification) {
        persistOverlayFrame(notification)
    }

    func windowDidResize(_ notification: Notification) {
        persistOverlayFrame(notification)
    }

    private static let defaultOverlayFrame = NSRect(x: 80, y: 620, width: 240, height: 96)

    func resetOverlayFrame() {
        // Cancel any pending debounced persist so a drag just before Reset
        // cannot write the pre-reset frame back over it.
        cancelPendingOverlayFramePersist()
        overlayFrame = Self.defaultOverlayFrame
        UITestingEnvironment.defaults.overlayFrame = overlayFrame
    }

    /// Cancels a pending debounced overlay-frame persist. Callers that write
    /// the frame directly (clamp, reset) must call this first so a stale
    /// delayed write cannot overwrite their frame.
    func cancelPendingOverlayFramePersist() {
        overlayFramePersistTask?.cancel()
        overlayFramePersistTask = nil
    }

    func openOverlayDetails() {
        onOverlayGraphClicked?()
    }

    private func refreshVisibleHistoryIfNeeded() {
        guard let hostID = primaryHost?.id else {
            recomputeDisplayPresentation(visibleHistorySamples: [])
            lastHistoryKey = nil
            return
        }

        let key = historyCacheKey(hostID: hostID, range: selectedRange)
        guard key != lastHistoryKey else { return }
        lastHistoryKey = key
        refreshVisibleHistory()
    }

    private func refreshVisibleHistory() {
        guard let hostID = primaryHost?.id else {
            recomputeDisplayPresentation(visibleHistorySamples: [])
            lastHistoryKey = nil
            return
        }

        let range = selectedRange
        let key = historyCacheKey(hostID: hostID, range: range)
        lastHistoryKey = key
        recomputeDisplayPresentation(visibleHistorySamples: [])
        historyTask?.cancel()
        historyTask = Task { [runtime] in
            let samples = await runtime.historySamples(
                hostID: hostID,
                since: Date().addingTimeInterval(-range.duration),
                limit: Self.visibleHistorySampleLimit(for: range)
            )
            await MainActor.run {
                guard self.lastHistoryKey == key else { return }
                self.recomputeDisplayPresentation(visibleHistorySamples: samples)
            }
        }
    }

    private func historyCacheKey(hostID: UUID, range: TimeRange, now: Date = Date()) -> String {
        let refreshBucket = Int(now.timeIntervalSince1970 / 30)
        return "\(hostID.uuidString)-\(range.rawValue)-\(refreshBucket)"
    }

    static func visibleHistorySampleLimit(for range: TimeRange) -> Int {
        max(300, min(4_000, Int(range.duration.rounded(.up)) + 300))
    }

    private func scheduleDisplayPresentationRecompute() {
        displayPresentationRecomputeScheduler.schedule { [weak self] in
            self?.recomputeDisplayPresentation()
        }
    }

    private func updateConfiguredHostsIfNeeded(_ snapshot: RuntimeSnapshot) {
        if configuredHosts != snapshot.hosts {
            configuredHosts = snapshot.hosts
        }
        if configuredPrimaryHostID != snapshot.primaryHostID {
            configuredPrimaryHostID = snapshot.primaryHostID
        }
    }

    private func recomputeDisplayPresentation(visibleHistorySamples: [PingResult]? = nil) {
        if let visibleHistorySamples {
            presentationVisibleHistorySamples = visibleHistorySamples
        }
        let now = Date()
        let includesAllHosts = overlayShowsAllHosts || popoverShowsAllHosts
        let preparation = PingScopeDisplayPreparation(
            snapshot: snapshot,
            selectedRange: selectedRange,
            visibleHistorySamples: presentationVisibleHistorySamples,
            includesAllHosts: includesAllHosts,
            presenter: presenter,
            now: now
        )
        let allHostVisibleSamples: [UUID: [PingResult]]? = if includesAllHosts {
            Dictionary(uniqueKeysWithValues: preparation.allHostGraphSeries.map { series in
                (series.host.id, series.samples)
            })
        } else {
            nil
        }
        let inputKey = DisplayPresentationInputKey(
            visibleSamples: preparation.visibleSamples,
            selectedRange: selectedRange,
            includesAllHosts: includesAllHosts,
            primaryHost: snapshot.primaryHost,
            hosts: snapshot.hosts,
            healthByHost: snapshot.healthByHost,
            allHostVisibleSamples: allHostVisibleSamples
        )
        guard inputKey != lastDisplayPresentationInputKey else { return }
        lastDisplayPresentationInputKey = inputKey

        liveDisplay.updateDisplayPresentation(
            PingScopeDisplayPresentation(
                snapshot: snapshot,
                preparation: preparation,
                includesAllHosts: includesAllHosts,
                presenter: presenter
            )
        )
        onPresentationChanged?()
    }

    private func applyHostOptimistically(_ host: HostConfig) {
        var hosts = snapshot.hosts
        if let index = hosts.firstIndex(where: { $0.id == host.id }) {
            hosts[index] = host
        } else {
            hosts.append(host)
        }
        liveDisplay.updateSnapshot(
            RuntimeSnapshot(
                hosts: hosts,
                primaryHostID: snapshot.primaryHostID ?? host.id,
                healthByHost: snapshot.healthByHost,
                samplesByHost: snapshot.samplesByHost
            )
        )
        updateConfiguredHostsIfNeeded(snapshot)
        recomputeDisplayPresentation()
        onMenuStateChanged?(menuBarState)
    }

    private func persistOverlayFrame(_ notification: Notification) {
        // The model may become the delegate of other windows; only the overlay
        // window's frame may be persisted as the overlay frame, or an unrelated
        // window's move teleports the overlay (potentially off-screen).
        guard let window = notification.object as? NSWindow, window is OverlayWindow else { return }
        overlayFrame = window.frame
        let frame = window.frame
        overlayFramePersistTask?.cancel()
        overlayFramePersistTask = Task {
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            await MainActor.run {
                UITestingEnvironment.defaults.overlayFrame = frame
            }
        }
    }

    private func persistHostState(_ snapshot: RuntimeSnapshot) {
        guard let persistedState = hostConfigPersistence.persist(snapshot, logger: DebugLog.write) else { return }
        guard let cloudSyncService else { return }
        let persistedHosts = persistedState.hosts
        let hostsByID = Dictionary(uniqueKeysWithValues: persistedHosts.map { ($0.id, $0) })
        let now = Date()
        // Even while sync is off, reserve new edits and tombstones once.
        guard cloudHostSyncCache.needsUpload(hostsByID: hostsByID, retryEnabled: isCloudSyncEnabled) else { return }
        // Capture edit time/token at queue time; a retry of unchanged failed
        // state reuses the original metadata so a stale retry cannot beat a
        // newer remote edit. A new edit gets fresh metadata.
        let queued = cloudHostSyncCache.prepareUpload(hosts: persistedHosts, now: now)
        let uploadModifiedAt = queued.modifiedAt
        let uploadSnapshotOrder = queued.orderToken
        let uploadSnapshot = queued.snapshot
        let deletedIDs = uploadSnapshot.deletedIDs
        cloudHostUploadObserver(persistedHosts)
        // Chained serially: concurrent persist tasks completing out of
        // order could otherwise upload stale snapshots last.
        let previousUploadTask = cloudHostUploadTask
        let previousReservationTask = cloudHostReservationTask
        let reservation = Task { @MainActor in
            // Separate actor hops are not FIFO; preserve local save order
            // without waiting for any earlier network upload.
            await previousReservationTask?.value
            // Record tombstones BEFORE waiting on the upload queue: a quit
            // during the wait must not lose the deletion (the cloud record
            // would resurrect the host on the next fetch). deleteHost below
            // re-marks idempotently before uploading.
            // Keep tombstones in this reservation chain so a later restore
            // observes the deletion before reserving an equal configuration.
            for id in deletedIDs {
                await cloudSyncService.markHostDeletion(id, snapshotOrder: uploadSnapshotOrder)
            }
            // Reserve the durable edit before waiting for earlier network
            // work; startup fetches must see its floor after a quit.
            await cloudSyncService.reserveHostEdits(
                persistedHosts,
                modifiedAt: uploadModifiedAt,
                snapshotOrder: uploadSnapshotOrder
            )
        }
        cloudHostReservationTask = reservation
        cloudHostUploadTask = Task { @MainActor in
            await reservation.value
            await previousUploadTask?.value
            guard isCloudSyncEnabled else {
                cloudHostSyncCache.recordUploadFinished(uploadSnapshot, uploaded: false)
                return
            }
            let uploaded = await cloudSyncService.uploadHosts(
                persistedHosts,
                modifiedAt: uploadModifiedAt,
                snapshotOrder: uploadSnapshotOrder
            )
            cloudHostSyncCache.recordUploadFinished(uploadSnapshot, uploaded: uploaded)
            for id in deletedIDs { await cloudSyncService.deleteHost(id: id, snapshotOrder: uploadSnapshotOrder) }
        }
    }

    private func configureCloudSync(isAutomaticLaunch: Bool) {
        guard let cloudSyncActivation else {
            cloudSyncStatusText = "Unavailable"
            return
        }
        let enabled = isCloudSyncEnabled
        let hosts = configuredHosts
        cloudSyncStatusTask?.cancel()
        cloudSyncStatusTask = nil
        cloudSyncConfigurationGeneration &+= 1
        let generation = cloudSyncConfigurationGeneration
        cloudSyncStatusText = enabled ? "Checking iCloud account…" : "Off"
        Task { @MainActor [weak self] in
            if let cloudSyncService = self?.cloudSyncService {
                await cloudSyncService.setPurgePauseHandler { [weak self] in
                    guard let self, self.cloudSyncConfigurationGeneration == generation else { return }
                    self.cloudSyncStatusTask?.cancel()
                    self.cloudSyncConfigurationGeneration &+= 1
                    self.isApplyingCloudSyncActivationState = true
                    self.isCloudSyncEnabled = false
                    self.isApplyingCloudSyncActivationState = false
                    self.cloudSyncStatusText = "iCloud data was cleared. Turn sync on again to resume."
                }
                await cloudSyncService.setAcceptedHostStateHandler { [weak self] state in
                    await self?.reconcileAcceptedCloudHostState(state)
                }
            }
            let state = if isAutomaticLaunch {
                await cloudSyncActivation.activatePersisted(hosts: hosts)
            } else {
                await cloudSyncActivation.setEnabledByUser(enabled, hosts: hosts)
            }
            guard let self, generation == cloudSyncConfigurationGeneration else { return }
            isApplyingCloudSyncActivationState = true
            isCloudSyncEnabled = state.isEnabled
            isApplyingCloudSyncActivationState = false
            cloudSyncStatusText = state.statusText
            guard state.shouldObserveStatus, let service = cloudSyncService else { return }
            cloudSyncStatusTask = Task { @MainActor [weak self] in
                for await status in await service.statusUpdates() {
                    guard !Task.isCancelled, let self, generation == self.cloudSyncConfigurationGeneration,
                          self.isCloudSyncEnabled else { return }
                    self.cloudSyncStatusText = status.settingsText
                }
            }
        }
    }

    func reconcileAcceptedCloudHostState(_ state: SharedHostStoreState) async {
        await hostMutationCommits.perform { [weak self] in
            guard let self else { return }
            let resolvedState = hostConfigPersistence.resolveAcceptedHostState(state)
            await acceptedHostReconciliationGate()

            let acceptedHosts = HostConfig.sanitizedHosts(resolvedState.hosts)
            let acceptedSnapshot = await runtime.reconcileAcceptedHostState(
                SharedHostStoreState(
                    hosts: acceptedHosts,
                    primaryHostID: resolvedState.primaryHostID,
                    selectedHostID: resolvedState.selectedHostID
                )
            )

            hostConfigPersistence.commitAcceptedHostState(resolvedState, primaryIsExplicit: acceptedSnapshot.primaryIsExplicit)
            cloudHostSyncCache.recordAccepted(hosts: acceptedHosts)
            processRuntimeSnapshot(acceptedSnapshot)
        }
    }

    func waitForHostMutationCommits() async {
        await hostMutationCommits.waitForIdle()
    }

    func waitForCloudHostUploads() async {
        await cloudHostUploadTask?.value
    }

    func performAutomaticHostMutation(
        _ mutation: @escaping @MainActor @Sendable (PingRuntime) async -> Void
    ) {
        performHostMutation(allowsUserManagedPersistence: false, mutation)
    }

    private func performUserHostMutation(
        _ mutation: @escaping @MainActor @Sendable (PingRuntime) async -> Void
    ) {
        performHostMutation(allowsUserManagedPersistence: true, mutation)
    }

    private func performHostMutation(
        allowsUserManagedPersistence: Bool,
        _ mutation: @escaping @MainActor @Sendable (PingRuntime) async -> Void
    ) {
        hostMutationCommits.enqueue { [weak self] in
            guard let self else { return }
            if allowsUserManagedPersistence {
                hostConfigPersistence.allowUserManagedPersistence()
            }
            await mutation(runtime)
            let committedSnapshot = await runtime.currentSnapshot()
            processRuntimeSnapshot(committedSnapshot)
        }
    }

    private func configureStartAtLogin(_ isEnabled: Bool) {
        do {
            if isEnabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            startAtLoginErrorText = nil
        } catch {
            startAtLoginErrorText = "Could not \(isEnabled ? "enable" : "disable") start at login: \(error.localizedDescription)"
            DebugLog.write("start at login configuration failed enabled=\(isEnabled) error=\(error.localizedDescription)")
            if startsAtLogin == isEnabled {
                isApplyingStartAtLoginChange = true
                startsAtLogin = !isEnabled
                isApplyingStartAtLoginChange = false
                UITestingEnvironment.defaults.startsAtLogin = startsAtLogin
            }
        }
    }

    private func recoveryStillApplies(
        _ alert: AlertDecision, original: [HostConfig], current: RuntimeSnapshot
    ) -> Bool {
        guard notificationRules.isEnabled, notificationRules.notifyOnRecovery,
              notificationRules.alertTypes.contains(.recovered) else { return false }
        let active = current.hosts.filter { $0.isEnabled && $0.hasSupportedMethod && $0.notifications != .muted }
        func unchanged(_ host: HostConfig) -> Bool {
            original.contains { MacOutageReceipts.sameTarget($0, host) }
        }
        switch alert {
        case let .recovered(id):
            let state = current.healthByHost[id]?.status
            return active.contains { $0.id == id && unchanged($0) } && (state == .healthy || state == .degraded)
        case .pathRecovered:
            return !active.isEmpty && active.allSatisfy {
                unchanged($0) && current.healthByHost[$0.id]?.latestResult?.isConnectivityFailure == false
            }
        default: return false
        }
    }

    static func diagnosisStillApplies(
        _ alert: AlertDecision, diagnosis: NetworkPerspectiveDiagnosis, rules: NotificationRuleSet
    ) -> Bool {
        // The runtime already qualified the streak. Recheck the present
        // diagnosis and preferences without requiring a second streak.
        var currentRules = rules
        currentRules.pathDegradedConsecutiveSamples = 1
        var engine = AlertDecisionEngine(rules: currentRules)
        return engine.diagnosisAlertCandidate(diagnosis)?.decision == alert
    }

    private static func isHostScopedAlert(_ alert: AlertDecision) -> Bool {
        switch alert {
        case .hostDown, .recovered, .highLatency: true
        default: false
        }
    }

    private func needsPermissionDelayValidation(sequence: UInt64, latestSequence: UInt64?) -> Bool {
        if sequence > permissionDelaySequenceLimit {
            // Overlapping inclusive windows share admissions; only an event
            // beyond the previous cutoff starts fresh tracking.
            admittedPermissionHostDownIDs.removeAll(keepingCapacity: true)
        }
        if let latestSequence {
            // Include events buffered behind the permission waiter, but keep
            // later ordinary transitions outside this finite freshness window.
            permissionDelaySequenceLimit = max(permissionDelaySequenceLimit, latestSequence)
        }
        return latestSequence != nil || (sequence > 0 && sequence <= permissionDelaySequenceLimit)
    }

    private func validatedRuntimeAlerts(
        _ alerts: [AlertDecision], current: RuntimeSnapshot?, receipts: MacOutageReceipts
    ) -> [AlertDecision] {
        if let current {
            suppressedPermissionHostDownIDs.formIntersection(current.hosts.map(\.id))
            admittedPermissionHostDownIDs.formIntersection(current.hosts.map(\.id))
        }
        return alerts.filter { alert in
            if case let .recovered(hostID) = alert,
               suppressedPermissionHostDownIDs.remove(hostID) != nil,
               notificationRules.alertTypes.contains(.hostDown) {
                // The core stream records handoff to this subscriber, not OS
                // notification delivery. Omit the recovery paired with a down
                // that became stale while the permission prompt was open.
                return false
            }
            guard let current else {
                if case let .hostDown(hostID) = alert {
                    suppressedPermissionHostDownIDs.remove(hostID)
                }
                return true
            }
            func eligibleHost(_ id: UUID) -> Bool {
                current.hosts.contains {
                    $0.id == id && $0.isEnabled && $0.hasSupportedMethod && $0.notifications != .muted
                }
            }
            let permitted: Bool
            switch alert {
            case let .hostDown(hostID):
                permitted = notificationRules.alertTypes.contains(.hostDown)
                    && eligibleHost(hostID) && current.healthByHost[hostID]?.status == .down
            case let .recovered(hostID):
                let status = current.healthByHost[hostID]?.status
                permitted = notificationRules.alertTypes.contains(.recovered) && notificationRules.notifyOnRecovery
                    && eligibleHost(hostID)
                    && (status == .healthy || status == .degraded)
            case let .highLatency(hostID):
                permitted = notificationRules.alertTypes.contains(.highLatency) && eligibleHost(hostID)
                    && (current.healthByHost[hostID]?.latestResult?.latency ?? .zero) >= notificationRules.latencyThreshold
            case .internetLoss:
                // A host alert can hold the stream behind a prompt. Recheck
                // an outage buffered there only after permission was granted.
                let active = current.hosts.filter { eligibleHost($0.id) }
                let latest = active.compactMap { current.healthByHost[$0.id]?.latestResult }
                let engine = AlertDecisionEngine(rules: notificationRules)
                permitted = active.count > 1 && latest.count == active.count
                    && engine.internetLossCandidate(results: latest) != nil
            case .localNetworkDown, .ispPathDown, .upstreamDown, .pathDegraded, .remoteServiceDown:
                let diagnosis = NetworkPerspectiveDiagnoser().diagnose(
                    hosts: current.hosts.filter { eligibleHost($0.id) }, healthByHost: current.healthByHost
                )
                permitted = Self.diagnosisStillApplies(alert, diagnosis: diagnosis, rules: notificationRules)
            case .pathRecovered:
                permitted = recoveryStillApplies(alert, original: current.hosts, current: current)
            default:
                permitted = false
            }
            let shouldDeliver = notificationRules.isEnabled && permitted
            if case let .hostDown(hostID) = alert {
                if shouldDeliver {
                    suppressedPermissionHostDownIDs.remove(hostID)
                    // Several pre-grant cycles can all match the same current
                    // down state. Admit it once without suppressing a later
                    // ordinary recovery for this already-admitted outage.
                    return admittedPermissionHostDownIDs.insert(hostID).inserted
                } else if !admittedPermissionHostDownIDs.contains(hostID),
                          current.hosts.contains(where: { $0.id == hostID }) {
                    suppressedPermissionHostDownIDs.insert(hostID)
                }
            } else if shouldDeliver, case let .recovered(hostID) = alert {
                admittedPermissionHostDownIDs.remove(hostID)
            }
            return shouldDeliver
        }.filter { receipts.admit($0, recoveryOnly: !notificationRules.alertTypes.contains(.hostDown)) }
    }

    private func startNetworkMonitoring() {
        networkTask?.cancel()
        networkTask = Task { [weak self] in
            guard let gatewayDetector = self?.gatewayDetector,
                  let gatewayEndpointResolver = self?.gatewayEndpointResolver,
                  let starlinkDetector = self?.starlinkDetector else { return }
            while !Task.isCancelled {
                let result = await Self.detectNetworkEndpointResult(
                    gatewayDetector: gatewayDetector,
                    gatewayEndpointResolver: gatewayEndpointResolver,
                    starlinkDetector: starlinkDetector,
                    removeMissingStarlink: true
                )
                guard !Task.isCancelled else { return }
                do {
                    guard let self else { return }
                    self.handleGatewayObservation(result.gatewayOutcome, resolvedHost: result.resolvedGateway)
                    self.reconcileStarlinkDetection(result.starlinkOutcome, removeMissing: result.removeMissingStarlink)
                }
                // NWPath changes and wake events trigger immediate refreshes. This
                // watchdog only covers missed system notifications.
                try? await Task.sleep(for: .seconds(30 * 60))
            }
        }
    }

    private func refreshCurrentWiFiName() {
        let name = Self.currentWiFiName() ?? NetworkInterfaceNormalizer.displayName(for: "wifi")
        networkCaptureStore.updateName(name, ifInterfaceMatches: "wifi")
    }

    var canRequestWiFiNameAccess: Bool {
        Self.wifiNameAccessStatus() == .notDetermined
    }

    var wifiNameAccessStatusText: String {
        switch Self.wifiNameAccessStatus() {
        case .authorized:
            return "Allowed"
        case .notDetermined:
            return "Not requested"
        case .denied:
            return "Blocked in System Settings"
        case .unavailable:
            return "Unavailable in this build"
        }
    }

    func requestWiFiNameAccess() {
        Self.requestWiFiLocationAuthorization()
        objectWillChange.send()
    }

    private func startNetworkPathMonitoring() {
        // Authorization changes arrive via CLLocationManagerDelegate, not
        // NWPathMonitor: refresh the Settings status and SSID then instead of
        // waiting for the next network-path change.
        Self.installWiFiAuthorizationHandler { [weak self] in
            Task { @MainActor [weak self] in
                self?.objectWillChange.send()
                self?.refreshCurrentWiFiName()
            }
        }
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let status = Self.networkStatus(from: path)
            let signature = Self.networkPathSignature(from: path)
            let interface = Self.networkInterface(from: path)
            let capture = NetworkCaptureResolver(
                activeInterfaceNames: Self.activeNetworkInterfaceNames,
                wifiName: { nil },
                cellularRadio: { nil }
            ).snapshot(interface: interface)
            self?.networkCaptureStore.update(capture)
            DispatchQueue.main.async { [weak self] in
                if interface == "wifi" {
                    self?.refreshCurrentWiFiName()
                }
                self?.handleNetworkPathUpdate(status: status, signature: signature)
            }
        }
        pathMonitor.start(queue: pathMonitorQueue)
    }

    private func handleNetworkPathUpdate(status: NetworkConnectivityStatus, signature: String) {
        let changedPath = signature != lastNetworkPathSignature
        DebugLog.write("network path update status=\(status.rawValue) changedPath=\(changedPath) signature=\(DebugLog.redacted(signature))")
        lastNetworkPathSignature = signature
        handleNetworkStatus(status, forceRestart: changedPath)

        guard status == .connected, changedPath else { return }
        refreshNetworkEndpoints(removeMissingStarlink: true, retryDelays: [.seconds(1), .seconds(3)])
    }

    func handleGatewayObservation(_ outcome: DefaultGatewayDetector.DetectionOutcome, resolvedHost: HostConfig?) {
        switch outcome {
        case let .detected(host):
            handleGatewayObservation(host.address, resolvedHost: resolvedHost)
        case .notFound:
            handleGatewayObservation(nil, resolvedHost: nil)
        case .failed:
            DebugLog.write("gateway observation failed currentStatus=\(currentNetworkStatus.rawValue)")
        case .cancelled:
            DebugLog.write("gateway observation cancelled currentStatus=\(currentNetworkStatus.rawValue)")
        }
    }

    private func handleGatewayObservation(_ gateway: String?, resolvedHost: HostConfig?) {
        DebugLog.write("gateway observation gateway=\(DebugLog.redacted(gateway)) currentStatus=\(currentNetworkStatus.rawValue)")
        if gateway == nil, currentNetworkStatus == .connected {
            handleNetworkStatus(.noInternet)
        }
        if let resolvedHost {
            syncDefaultGatewayHost(resolvedHost)
        }
        // A missing route during a handoff is not a new gateway. Keep the
        // last address and retry only while observing the same destination.
        guard let gateway else { return }
        if let previous = lastObservedGateway, previous != gateway {
            pendingGatewayChange = GatewayChange(previous: previous, current: gateway)
        }
        lastObservedGateway = gateway
        guard pendingGatewayChange != nil, gatewayDeliveryTask == nil else { return }
        gatewayDeliveryTask = Task { [weak self] in
            guard let self else { return }
            defer { if !Task.isCancelled { gatewayDeliveryTask = nil } }
            while let change = pendingGatewayChange, !Task.isCancelled {
                let dispatcher = notificationDispatcher
                let hosts = snapshot.hosts
                _ = await runtime.attemptNetworkChange(
                    previousGateway: change.previous, currentGateway: change.current
                ) { alert in
                    await dispatcher.deliverIfAuthorized(alert, hosts: hosts)
                }
                // Only a new destination supersedes an in-flight observation.
                guard pendingGatewayChange?.id == change.id else { continue }
                // The dispatcher already retried a rejection. Do not
                // replay this observation at the next half-hour poll.
                pendingGatewayChange = nil
                return
            }
        }
    }

    private func clearGatewayObservations() {
        gatewayDeliveryTask?.cancel()
        gatewayDeliveryTask = nil
        pendingGatewayChange = nil
        lastObservedGateway = nil
    }

    private func handleNetworkStatus(_ status: NetworkConnectivityStatus, forceRestart: Bool = false) {
        let changedStatus = status != currentNetworkStatus
        guard changedStatus || forceRestart else { return }
        DebugLog.write("network status handled status=\(status.rawValue) changedStatus=\(changedStatus) forceRestart=\(forceRestart)")
        if changedStatus {
            currentNetworkStatus = status
            onPresentationChanged?()
            if widgetsEnabled {
                publishWidgetSnapshot(snapshot)
            }
        }
        if status == .connected {
            startNetworkMonitoring()
        }
        Task { await runtime.restartScheduler() }
        guard changedStatus else { return }
        guard status != .noInternet else { return }
        guard notificationRules.isEnabled, enabledNetworkStatusAlerts.contains(status) else { return }
        Task {
            await notificationDispatcher.deliver(.networkStatus(status), hosts: snapshot.hosts, waitForPendingAuthorization: false)
        }
    }

}

@MainActor
private final class HostMutationCommitQueue {
    private var tail: Task<Void, Never>?

    @discardableResult
    func enqueue(_ operation: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        let previous = tail
        let next = Task { @MainActor in
            await previous?.value
            await operation()
        }
        tail = next
        return next
    }

    func perform(_ operation: @escaping @MainActor () async -> Void) async {
        await enqueue(operation).value
    }

    func waitForIdle() async {
        await tail?.value
    }
}
