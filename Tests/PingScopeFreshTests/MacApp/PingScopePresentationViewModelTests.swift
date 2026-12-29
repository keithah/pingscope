import Combine
import Security
import XCTest
@testable import PingScope
import PingScopeCore
import PingScopeCloudSync

@MainActor
final class PingScopePresentationViewModelTests: XCTestCase {
    func testQuitWaitsForPendingHostMutationBeforeStopping() async {
        let runtime = PingRuntime(
            hostStore: HostStore(defaultHosts: []),
            scheduler: MeasurementScheduler(probeFactory: PresentationNoopProbeFactory())
        )
        let model = PingScopeModel(runtimeForTesting: runtime)
        let gate = PresentationHostMutationGate()
        var finished = false
        model.performAutomaticHostMutation { _ in
            await gate.wait()
            finished = true
        }
        let release = Task {
            try? await Task.sleep(for: .milliseconds(75))
            await gate.release()
        }
        await model.stopAndFlush()
        XCTAssertTrue(finished)
        await release.value
        await model.waitForHostMutationCommits()
    }

    func testStartedMacModelDoesNotRetainItselfThroughRuntimeStreams() async {
        let runtime = PingRuntime(
            hostStore: HostStore(defaultHosts: []),
            scheduler: MeasurementScheduler(probeFactory: PresentationNoopProbeFactory())
        )
        weak var weakModel: PingScopeModel?
        do {
            let model = PingScopeModel(runtimeForTesting: runtime)
            weakModel = model
            model.startRuntimeSubscriptions()
        }

        for _ in 0..<100 where weakModel != nil {
            await Task.yield()
        }
        XCTAssertNil(weakModel)
        await runtime.stop()
    }
    func testMacPersistedCloudSyncUsesCrashLoopGuardWhenContainerEntitlementIsAbsent() async throws {
        let task = SecTaskCreateFromSelf(nil)
        let entitlement = task.flatMap {
            SecTaskCopyValueForEntitlement(
                $0,
                "com.apple.developer.icloud-container-identifiers" as CFString,
                nil
            ) as? [String]
        }
        try XCTSkipIf(
            entitlement?.contains(PingScopeCloudKitModel.containerIdentifier) == true,
            "The signed Xcode test host has the CloudKit entitlement; SwiftPM covers the absent-entitlement path."
        )
        let suiteName = "PingScopePresentationCrashGuardTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let enabledKey = PingScopeCloudSyncPreference.enabledKey
        let failureKey = PingScopeCloudSyncPreference.automaticStartFailureCountKey
        defaults.set(true, forKey: enabledKey)
        defaults.set(
            PingScopeCloudSyncActivationController.defaultMaximumAutomaticStartFailures - 1,
            forKey: failureKey
        )

        let model = PingScopeModel(cloudSyncDefaultsSuiteName: suiteName)
        let activationFinished = expectation(description: "persisted CloudKit activation finished")
        var cancellable: AnyCancellable?
        if model.cloudSyncStatusText == "Checking iCloud account…" {
            cancellable = model.$cloudSyncStatusText
                .dropFirst()
                .filter { $0 != "Checking iCloud account…" }
                .prefix(1)
                .sink { _ in activationFinished.fulfill() }
            await fulfillment(of: [activationFinished], timeout: 10)
        }
        withExtendedLifetime(cancellable) {}

        XCTAssertFalse(model.isCloudSyncEnabled)
        XCTAssertFalse(defaults.bool(forKey: enabledKey))
        XCTAssertTrue(model.cloudSyncStatusText.contains("turned off"))
        XCTAssertTrue(model.cloudSyncStatusText.contains("iCloud.com.hadm.PingScope"))
    }

    func testLiveDisplayUpdatesDoNotPublishThroughSettingsModel() {
        let model = PingScopeModel()
        var modelChangeCount = 0
        var liveDisplayChangeCount = 0
        let modelCancellable = model.objectWillChange.sink {
            modelChangeCount += 1
        }
        let liveDisplayCancellable = model.liveDisplay.objectWillChange.sink {
            liveDisplayChangeCount += 1
        }
        let host = HostConfig(displayName: "Edge", address: "1.1.1.1")

        model.liveDisplay.updateSnapshot(
            RuntimeSnapshot(
                hosts: [host],
                primaryHostID: host.id,
                healthByHost: [:],
                samplesByHost: [:]
            )
        )
        model.liveDisplay.updateDisplayPresentation(PingScopeDisplayPresentation())

        XCTAssertEqual(liveDisplayChangeCount, 2)
        XCTAssertEqual(modelChangeCount, 0)
        withExtendedLifetime((modelCancellable, liveDisplayCancellable)) {}
    }

    func testDisplayPresentationRecomputeSchedulerCoalescesBurst() async {
        let scheduler = DisplayPresentationRecomputeScheduler(delay: .milliseconds(10))
        let recomputed = expectation(description: "presentation recomputed")
        var recomputeCount = 0

        for _ in 0..<5 {
            scheduler.schedule {
                recomputeCount += 1
                recomputed.fulfill()
            }
        }

        await fulfillment(of: [recomputed], timeout: 1)
        XCTAssertEqual(recomputeCount, 1)
    }

    func testDisplayPresentationInputKeyTracksVisibleInputs() {
        let host = HostConfig(displayName: "Primary", address: "1.1.1.1")
        let sample = PingResult.success(
            hostID: host.id,
            latency: .milliseconds(12),
            timestamp: Date(timeIntervalSince1970: 100)
        )
        let baseline = DisplayPresentationInputKey(
            visibleSamples: [sample],
            selectedRange: .fiveMinutes,
            includesAllHosts: false,
            primaryHost: host,
            hosts: [host],
            healthByHost: [:],
            allHostVisibleSamples: nil
        )

        XCTAssertEqual(baseline, baseline)
        XCTAssertNotEqual(
            baseline,
            DisplayPresentationInputKey(
                visibleSamples: [],
                selectedRange: .fiveMinutes,
                includesAllHosts: false,
                primaryHost: host,
                hosts: [host],
                healthByHost: [:],
                allHostVisibleSamples: nil
            )
        )
    }

    func testDisplayPresentationSampleFingerprintTracksCountAndNewestSamplePerHost() {
        let firstHostID = UUID()
        let secondHostID = UUID()
        let first = PingResult.success(hostID: firstHostID, latency: .milliseconds(10), timestamp: Date(timeIntervalSince1970: 100))
        let newest = PingResult.success(hostID: firstHostID, latency: .milliseconds(20), timestamp: Date(timeIntervalSince1970: 200))
        let otherHost = PingResult.success(hostID: secondHostID, latency: .milliseconds(30), timestamp: Date(timeIntervalSince1970: 150))

        XCTAssertEqual(
            DisplayPresentationSampleFingerprint(samples: [first, newest, otherHost]),
            DisplayPresentationSampleFingerprint(samples: [otherHost, first, newest])
        )
        XCTAssertNotEqual(
            DisplayPresentationSampleFingerprint(samples: [first, newest]),
            DisplayPresentationSampleFingerprint(samples: [first])
        )
        XCTAssertNotEqual(
            DisplayPresentationSampleFingerprint(samples: [first]),
            DisplayPresentationSampleFingerprint(samples: [newest])
        )
    }

    func testDisplayPresentationSampleFingerprintUsesGreatestIDToBreakNewestTimestampTie() throws {
        let hostID = UUID()
        let timestamp = Date(timeIntervalSince1970: 100)
        let lowerID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        let greaterID = UUID(uuidString: "FFFFFFFF-FFFF-FFFF-FFFF-FFFFFFFFFFFF")!
        let lower = PingResult(id: lowerID, hostID: hostID, timestamp: timestamp, latency: .milliseconds(10), failureReason: nil)
        let greater = PingResult(id: greaterID, hostID: hostID, timestamp: timestamp, latency: .milliseconds(20), failureReason: nil)

        let fingerprint = DisplayPresentationSampleFingerprint(samples: [greater, lower])

        XCTAssertEqual(try XCTUnwrap(fingerprint.hosts.first).count, 2)
        XCTAssertEqual(try XCTUnwrap(fingerprint.hosts.first).newestSampleID, greaterID)
        XCTAssertEqual(try XCTUnwrap(fingerprint.hosts.first).newestTimestamp, timestamp)
    }

    func testDisplayPresentationSampleFingerprintMatchesUnorderedEquivalenceOracle() {
        struct OracleHost: Equatable {
            let hostID: UUID
            let count: Int
            let newestSampleID: UUID
            let newestTimestamp: Date
        }

        func oracle(_ samples: [PingResult]) -> [OracleHost] {
            Dictionary(grouping: samples, by: \PingResult.hostID)
                .map { hostID, hostSamples in
                    let newest = hostSamples.max { lhs, rhs in
                        if lhs.timestamp != rhs.timestamp {
                            return lhs.timestamp < rhs.timestamp
                        }
                        return lhs.id.uuidString < rhs.id.uuidString
                    }!
                    return OracleHost(
                        hostID: hostID,
                        count: hostSamples.count,
                        newestSampleID: newest.id,
                        newestTimestamp: newest.timestamp
                    )
                }
                .sorted { $0.hostID.uuidString < $1.hostID.uuidString }
        }

        let firstHostID = UUID(uuidString: "10000000-0000-0000-0000-000000000000")!
        let secondHostID = UUID(uuidString: "20000000-0000-0000-0000-000000000000")!
        let lowerSampleID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        let greaterSampleID = UUID(uuidString: "00000000-0000-0000-0000-0000000000FF")!
        let old = PingResult(
            id: UUID(),
            hostID: firstHostID,
            timestamp: Date(timeIntervalSince1970: 100),
            latency: .milliseconds(10),
            failureReason: nil
        )
        let tiedLower = PingResult(
            id: lowerSampleID,
            hostID: firstHostID,
            timestamp: Date(timeIntervalSince1970: 200),
            latency: .milliseconds(20),
            failureReason: nil
        )
        let tiedGreater = PingResult(
            id: greaterSampleID,
            hostID: firstHostID,
            timestamp: Date(timeIntervalSince1970: 200),
            latency: .milliseconds(30),
            failureReason: nil
        )
        let otherHost = PingResult(
            id: UUID(),
            hostID: secondHostID,
            timestamp: Date(timeIntervalSince1970: 150),
            latency: .milliseconds(40),
            failureReason: nil
        )
        let samples = [old, tiedLower, tiedGreater, otherHost]
        let reordered = [otherHost, tiedGreater, old, tiedLower]

        for input in [samples, reordered] {
            let actual = DisplayPresentationSampleFingerprint(samples: input).hosts.map {
                OracleHost(
                    hostID: $0.hostID,
                    count: $0.count,
                    newestSampleID: $0.newestSampleID!,
                    newestTimestamp: $0.newestTimestamp!
                )
            }
            XCTAssertEqual(actual, oracle(input))
        }
        XCTAssertEqual(
            DisplayPresentationSampleFingerprint(samples: samples),
            DisplayPresentationSampleFingerprint(samples: reordered)
        )
        let additionalOld = PingResult(
            id: UUID(),
            hostID: firstHostID,
            timestamp: Date(timeIntervalSince1970: 50),
            latency: .milliseconds(5),
            failureReason: nil
        )
        XCTAssertNotEqual(
            DisplayPresentationSampleFingerprint(samples: samples),
            DisplayPresentationSampleFingerprint(samples: samples + [additionalOld])
        )
        let newest = PingResult(
            id: UUID(),
            hostID: firstHostID,
            timestamp: Date(timeIntervalSince1970: 300),
            latency: .milliseconds(50),
            failureReason: nil
        )
        XCTAssertNotEqual(
            DisplayPresentationSampleFingerprint(samples: samples),
            DisplayPresentationSampleFingerprint(samples: [old, tiedLower, newest, otherHost])
        )
    }

    func testDisplayPresentationConsumesPreparedSamplesWithoutMaterializingThemAgain() {
        let host = HostConfig(displayName: "Primary", address: "1.1.1.1")
        let preparedSample = PingResult.success(
            hostID: host.id,
            latency: .milliseconds(42),
            timestamp: Date(timeIntervalSince1970: 100)
        )
        let snapshot = RuntimeSnapshot(
            hosts: [host],
            primaryHostID: host.id,
            healthByHost: [:],
            samplesByHost: [:]
        )
        let preparation = PingScopeDisplayPreparation(
            visibleHistorySamples: [preparedSample],
            visibleSamples: [preparedSample],
            allHostGraphSeries: []
        )

        let presentation = PingScopeDisplayPresentation(
            snapshot: snapshot,
            preparation: preparation,
            includesAllHosts: false,
            presenter: DisplayStatePresenter()
        )

        XCTAssertEqual(presentation.visibleHistorySamples, [preparedSample])
        XCTAssertEqual(presentation.visibleSamples, [preparedSample])
        XCTAssertEqual(presentation.primaryStats.transmitted, 1)
    }

    func testOverlayPresentationViewModelRefreshesOverlayPreferences() {
        let oldShowsAllHosts = UserDefaults.standard.overlayShowsAllHosts
        let oldShowsLegend = UserDefaults.standard.overlayShowsLegend
        defer {
            UserDefaults.standard.overlayShowsAllHosts = oldShowsAllHosts
            UserDefaults.standard.overlayShowsLegend = oldShowsLegend
        }

        let model = PingScopeModel()
        model.overlayShowsAllHosts = false
        model.overlayShowsLegend = false

        let viewModel = OverlayPresentationViewModel(model: model)
        XCTAssertFalse(viewModel.presentation.showsAllHosts)
        XCTAssertFalse(viewModel.presentation.showsLegend)

        viewModel.selectAllHosts()
        viewModel.toggleLegend()

        XCTAssertTrue(model.overlayShowsAllHosts)
        XCTAssertTrue(model.overlayShowsLegend)
        XCTAssertTrue(viewModel.presentation.showsAllHosts)
        XCTAssertTrue(viewModel.presentation.showsLegend)
    }

    func testStatusPopoverPresentationViewModelRefreshesRangeAndHostMode() {
        let oldPopoverShowsAllHosts = UserDefaults.standard.popoverShowsAllHosts
        defer {
            UserDefaults.standard.popoverShowsAllHosts = oldPopoverShowsAllHosts
        }

        let model = PingScopeModel()
        model.selectedRange = .fiveMinutes
        model.popoverShowsAllHosts = false

        let viewModel = StatusPopoverPresentationViewModel(model: model)
        XCTAssertEqual(viewModel.presentation.selectedRange, .fiveMinutes)
        XCTAssertFalse(viewModel.presentation.popoverShowsAllHosts)

        viewModel.setSelectedRange(.oneHour)
        viewModel.selectAllHosts()

        XCTAssertEqual(model.selectedRange, .oneHour)
        XCTAssertTrue(model.popoverShowsAllHosts)
        XCTAssertEqual(viewModel.presentation.selectedRange, .oneHour)
        XCTAssertTrue(viewModel.presentation.popoverShowsAllHosts)
    }

    func testShareGraphAppearanceResolvesForcedColorSchemes() {
        XCTAssertEqual(PingScopeShareGraphAppearance.light.resolvedColorScheme, .light)
        XCTAssertEqual(PingScopeShareGraphAppearance.dark.resolvedColorScheme, .dark)
    }

    func testShareGraphCurrentAppearanceFollowsEffectiveAppAppearance() throws {
        let darkAppearance = try XCTUnwrap(NSAppearance(named: .darkAqua))
        let lightAppearance = try XCTUnwrap(NSAppearance(named: .aqua))

        XCTAssertEqual(PingScopeShareGraphAppearance.resolvedColorScheme(for: darkAppearance), .dark)
        XCTAssertEqual(PingScopeShareGraphAppearance.resolvedColorScheme(for: lightAppearance), .light)
    }

    func testShareGraphPresentationUsesSelectedAppearanceColorScheme() async {
        let model = PingScopeModel()

        let lightPresentation = await model.shareGraphPresentation(options: PingScopeShareGraphOptions(appearance: .light))
        let darkPresentation = await model.shareGraphPresentation(options: PingScopeShareGraphOptions(appearance: .dark))

        XCTAssertEqual(lightPresentation.colorScheme, .light)
        XCTAssertEqual(darkPresentation.colorScheme, .dark)
    }

    func testMacDisplayModeDefaultsToSignalAndPersistsRing() {
        let suiteName = "PingScopeDisplayModeTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        defaults.removeObject(forKey: "pingScopeDisplayMode")
        XCTAssertEqual(defaults.pingScopeDisplayMode, .signal)

        defaults.pingScopeDisplayMode = .ring
        XCTAssertEqual(defaults.pingScopeDisplayMode, .ring)
    }

    func testDisplayModeFlowsIntoPopoverAndOverlayPresentations() {
        let oldDisplayMode = UserDefaults.standard.pingScopeDisplayMode
        defer { UserDefaults.standard.pingScopeDisplayMode = oldDisplayMode }

        let model = PingScopeModel()
        model.displayMode = .ring

        let popoverViewModel = StatusPopoverPresentationViewModel(model: model)
        let overlayViewModel = OverlayPresentationViewModel(model: model)

        XCTAssertEqual(popoverViewModel.presentation.displayMode, .ring)
        XCTAssertEqual(overlayViewModel.presentation.displayMode, .ring)

        model.displayMode = .signal
        popoverViewModel.refresh()
        overlayViewModel.refresh()

        XCTAssertEqual(popoverViewModel.presentation.displayMode, .signal)
        XCTAssertEqual(overlayViewModel.presentation.displayMode, .signal)
    }

    func testDisplayModeKeepsRingForAllHosts() {
        let oldDisplayMode = UserDefaults.standard.pingScopeDisplayMode
        let oldPopoverShowsAllHosts = UserDefaults.standard.popoverShowsAllHosts
        let oldOverlayShowsAllHosts = UserDefaults.standard.overlayShowsAllHosts
        defer {
            UserDefaults.standard.pingScopeDisplayMode = oldDisplayMode
            UserDefaults.standard.popoverShowsAllHosts = oldPopoverShowsAllHosts
            UserDefaults.standard.overlayShowsAllHosts = oldOverlayShowsAllHosts
        }

        let model = PingScopeModel()
        model.displayMode = .ring
        model.popoverShowsAllHosts = true
        model.overlayShowsAllHosts = true

        XCTAssertEqual(StatusPopoverPresentation(model: model).displayMode, .ring)
        XCTAssertEqual(OverlayPresentation(model: model).displayMode, .ring)
    }

    func testOverlayCompactModeDefaultsToExpandedAndPersistsExplicitCompact() {
        let suiteName = "PingScopeOverlayCompactModeTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        defaults.removeObject(forKey: "overlayCompactMode")
        XCTAssertFalse(defaults.overlayCompactMode)

        defaults.overlayCompactMode = true
        XCTAssertTrue(defaults.overlayCompactMode)
    }

    func testPingIntervalSelectionIsMixedWhenHostIntervalsDiffer() {
        XCTAssertEqual(
            PingIntervalPresentation.commonSelection(for: [.seconds(2), .seconds(2)]),
            2_000
        )
        XCTAssertNil(
            PingIntervalPresentation.commonSelection(for: [.seconds(2), .seconds(5)])
        )
    }

    func testSavingDraftHostOptimisticallyUpdatesVisibleSnapshot() {
        let suiteName = "PingScopeSavingDraftHostTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let hostID = HostConfig.defaultInternet.id
        defaults.hostConfigs = [.defaultInternet]
        defaults.primaryHostID = hostID
        let model = PingScopeModel(cloudSyncDefaultsSuiteName: suiteName)

        model.selectHostForEditing(hostID)
        model.draftIntervalMilliseconds = 30_000
        model.addDraftHost()

        let savedHost = model.snapshot.hosts.first { $0.id == hostID }
        XCTAssertEqual(savedHost?.interval, .milliseconds(30_000))
    }

    func testWidgetSnapshotPublishQueuePersistsLatestSnapshot() async throws {
        let oldWidgetsEnabled = UserDefaults.standard.widgetsEnabled
        let oldWidgetSharingOptedIn = UserDefaults.standard.widgetSharingOptedIn
        let suiteName = "pingscope-model-widget-tests-\(UUID().uuidString)"
        let inspectionDefaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer {
            UserDefaults.standard.widgetsEnabled = oldWidgetsEnabled
            UserDefaults.standard.widgetSharingOptedIn = oldWidgetSharingOptedIn
            inspectionDefaults.removePersistentDomain(forName: suiteName)
        }

        let model = PingScopeModel()
        model.widgetSnapshotStore = WidgetSnapshotStore(suiteName: suiteName, key: "snapshot")
        model.widgetsEnabled = true
        let host = HostConfig(displayName: "Edge", address: "1.1.1.1")

        // The second snapshot must be a genuine widget-state change (status /
        // failure reason): latency-only changes are volatile per-ping noise and
        // are deliberately absorbed by the publish throttle.
        model.publishWidgetSnapshot(runtimeSnapshot(host: host, latencyMilliseconds: 12))
        model.publishWidgetSnapshot(runtimeSnapshot(host: host, latencyMilliseconds: 34, isFailure: true))
        await model.widgetSnapshotPublishTask?.value

        let saved = await model.widgetSnapshotStore?.load()
        XCTAssertEqual(saved?.health.first?.failureReason, .timeout)
    }

    func testGatewayObservationEnablesLocalNetworkAndSyncsResolvedHost() {
        let oldAllowsLocalNetworkProbes = UserDefaults.standard.allowsLocalNetworkProbes
        defer {
            UserDefaults.standard.allowsLocalNetworkProbes = oldAllowsLocalNetworkProbes
        }
        let model = PingScopeModel()
        model.allowsLocalNetworkProbes = false
        let gateway = DefaultGatewayDetector.gatewayHost(address: "192.168.1.1")

        model.handleGatewayObservation(.detected(gateway), resolvedHost: gateway)

        XCTAssertTrue(model.allowsLocalNetworkProbes)
    }

    func testGatewayDraftEditedIntoPublicHostDoesNotEnableLocalProbes() {
        let previous = UserDefaults.standard.allowsLocalNetworkProbes
        defer { UserDefaults.standard.allowsLocalNetworkProbes = previous }
        let model = PingScopeModel()
        model.allowsLocalNetworkProbes = false
        model.loadDraft(
            from: DefaultGatewayDetector.gatewayHost(address: "192.168.1.1"),
            enablesLocalNetworkProbesOnSave: true
        )
        model.draftHostAddress = "1.1.1.1"
        model.draftNetworkTier = nil
        model.addDraftHost()
        XCTAssertFalse(model.allowsLocalNetworkProbes)

        model.loadDraft(
            from: DefaultGatewayDetector.gatewayHost(address: "192.168.1.1"),
            enablesLocalNetworkProbesOnSave: true
        )
        model.addDraftHost()
        XCTAssertTrue(model.allowsLocalNetworkProbes)
    }

    func testCancelledOrBlockedGatewayDraftNeverEnablesLocalProbes() {
        let previous = UserDefaults.standard.allowsLocalNetworkProbes
        defer { UserDefaults.standard.allowsLocalNetworkProbes = previous }
        let model = PingScopeModel()
        model.allowsLocalNetworkProbes = false
        let gateway = DefaultGatewayDetector.gatewayHost(address: "192.168.1.1")
        model.presentDetectedGatewayDraft(gateway)
        XCTAssertFalse(model.allowsLocalNetworkProbes)
        XCTAssertTrue(model.pendingDraftEnablesLocalNetworkProbes)
        model.clearDraftHost()
        XCTAssertFalse(model.allowsLocalNetworkProbes)
        XCTAssertFalse(model.pendingDraftEnablesLocalNetworkProbes)

        let unrelated = HostConfig(displayName: "Unrelated", address: "1.1.1.1")
        model.loadDraft(from: unrelated)
        model.presentDetectedGatewayDraft(gateway)
        XCTAssertEqual(model.draftHost.id, unrelated.id)
        XCTAssertFalse(model.pendingDraftEnablesLocalNetworkProbes)
        XCTAssertFalse(model.allowsLocalNetworkProbes)
        XCTAssertTrue(model.gatewayDetectionText?.contains("save or cancel the open editor first") == true)

        model.beginAddingHost()
        let draftID = model.draftHost.id
        model.presentDetectedGatewayDraft(gateway)
        XCTAssertEqual(model.draftHost.id, draftID)
        XCTAssertFalse(model.pendingDraftEnablesLocalNetworkProbes)
        XCTAssertFalse(model.allowsLocalNetworkProbes)
    }

    func testDetectedGatewayPreservesConfiguredSettingsAndUnsavedEdits() {
        let previous = UserDefaults.standard.allowsLocalNetworkProbes
        defer { UserDefaults.standard.allowsLocalNetworkProbes = previous }
        let model = PingScopeModel()
        model.allowsLocalNetworkProbes = false
        var configured = DefaultGatewayDetector.gatewayHost(address: "192.168.1.1")
        configured.displayName = "Configured router"
        configured.interval = .seconds(23)
        configured.timeout = .seconds(4)
        configured.thresholds = LatencyThresholds(degradedMilliseconds: 350, downAfterFailures: 7)
        configured.notifications = .muted
        configured.displayColor = HostDisplayColor(red: 0.2, green: 0.4, blue: 0.6)
        configured.isEnabled = false
        model.liveDisplay.updateSnapshot(runtimeSnapshot(host: configured, latencyMilliseconds: 10))
        let detected = DefaultGatewayDetector.gatewayHost(address: configured.address)
        XCTAssertNotEqual(detected.id, configured.id)

        model.presentDetectedGatewayDraft(detected)
        XCTAssertEqual(model.draftHost.id, configured.id)
        XCTAssertEqual(model.draftHost, configured)
        XCTAssertEqual(model.snapshot.hosts, [configured], "detection must not save the preset before review")
        XCTAssertFalse(model.allowsLocalNetworkProbes)

        // A changed gateway address matches the saved preset by name. The
        // open editor must keep its unsaved fields while refreshing the endpoint.
        configured.displayName = detected.displayName
        model.liveDisplay.updateSnapshot(runtimeSnapshot(host: configured, latencyMilliseconds: 10))
        model.loadDraft(from: configured)
        model.draftHostName = "My router"
        model.draftIntervalMilliseconds = 31_000
        model.draftDegradedThresholdMilliseconds = 450
        model.draftNotificationPolicy = .enabled
        model.draftDisplayColor = HostDisplayColor(red: 0.3, green: 0.5, blue: 0.7)
        model.draftMethod = .tcp
        model.draftPort = 8443
        var edited = model.draftHost
        let movedGateway = DefaultGatewayDetector.gatewayHost(address: "192.168.2.1")
        edited.address = movedGateway.address
        model.presentDetectedGatewayDraft(movedGateway)
        XCTAssertEqual(model.editingHostID, configured.id)
        XCTAssertEqual(model.draftHost.id, configured.id)
        XCTAssertEqual(model.draftHost.address, movedGateway.address)
        XCTAssertEqual(model.draftHost, edited)
        XCTAssertTrue(model.gatewayDetectionText?.contains("review and save the host") == true)
        model.addDraftHost()
        XCTAssertEqual(model.snapshot.hosts.map(\.id), [configured.id], "Save must replace the existing host, not add a duplicate")
        XCTAssertTrue(model.allowsLocalNetworkProbes)
    }

    func testRepeatedManualGatewayDetectionsAdvanceUntouchedDraftAndSaveLatestEndpoint() async throws {
        for opensExistingEditor in [false, true] {
            for returnsToOriginal in [false, true] {
                try await withDetectedHostFixture(isStarlink: false) { model, runtime, configured in
                    model.liveDisplay.updateSnapshot(await runtime.currentSnapshot())
                    model.allowsLocalNetworkProbes = false
                    if opensExistingEditor {
                        model.loadDraft(from: configured)
                    }
                    var first = configured
                    first.address = "192.168.2.1"
                    first.method = .https
                    first.port = 443
                    first.tier = .ispEdge
                    var latest = configured
                    if !returnsToOriginal {
                        latest.address = "192.168.3.1"
                        latest.method = .udp
                        latest.port = 53
                        latest.tier = .upstream
                    }
                    model.presentDetectedGatewayDraft(first)
                    model.draftHostName = "Unsaved router name"
                    model.draftIntervalMilliseconds = 31_000
                    model.draftTestResultText = "12ms"

                    model.presentDetectedGatewayDraft(latest)

                    var expected = latest
                    expected.displayName = "Unsaved router name"
                    expected.interval = .seconds(31)
                    XCTAssertEqual(model.draftHost, expected)
                    XCTAssertNil(model.draftTestResultText)
                    XCTAssertEqual(model.snapshot.hosts, [configured], "manual detection remains draft-only")
                    XCTAssertFalse(model.allowsLocalNetworkProbes)
                    XCTAssertTrue(model.gatewayDetectionText?.contains(latest.address) == true)

                    model.addDraftHost()
                    await model.waitForHostMutationCommits()
                    let saved = await runtime.currentSnapshot()
                    XCTAssertEqual(saved.hosts, [expected], "Save must persist the latest detection under the existing identity")
                }
            }
        }
    }

    func testRepeatedManualGatewayDetectionsUpdateUnsavedDraftAndSaveLatestEndpoint() async throws {
        for returnsToOriginal in [false, true] {
            try await withDetectedHostFixture(isStarlink: false, includesConfiguredHost: false) { model, runtime, detected in
                let initial = await runtime.currentSnapshot()
                let configuredBeforeDetection = model.configuredHosts
                model.liveDisplay.updateSnapshot(initial)
                model.allowsLocalNetworkProbes = false
                var first = detected
                first.method = .tcp
                first.port = 80
                model.presentDetectedGatewayDraft(first)
                model.draftHostName = "My unsaved router"
                model.draftIntervalMilliseconds = 31_000
                model.draftNotificationPolicy = .enabled
                model.draftDisplayColor = HostDisplayColor(red: 0.3, green: 0.5, blue: 0.7)
                var expected = model.draftHost
                var intermediate = DefaultGatewayDetector.gatewayHost(address: "192.168.2.1")
                intermediate.method = .udp
                intermediate.port = 53
                intermediate.tier = .upstream
                XCTAssertNotEqual(intermediate.id, first.id)
                model.draftTestResultText = "12ms"

                model.presentDetectedGatewayDraft(intermediate)

                expected.address = intermediate.address
                expected.method = intermediate.method
                expected.port = intermediate.port
                expected.tier = intermediate.tier
                XCTAssertEqual(model.draftHost, expected, "a new resolver UUID must refresh the same unsaved draft")
                XCTAssertNil(model.draftTestResultText)
                var latest = DefaultGatewayDetector.gatewayHost(
                    address: returnsToOriginal ? first.address : "192.168.3.1"
                )
                latest.method = returnsToOriginal ? first.method : .https
                latest.port = returnsToOriginal ? first.port : 443
                latest.tier = returnsToOriginal ? first.tier : .ispEdge
                XCTAssertNotEqual(latest.id, first.id)
                XCTAssertNotEqual(latest.id, intermediate.id)
                model.draftTestResultText = "18ms"

                model.presentDetectedGatewayDraft(latest)

                expected.address = latest.address
                expected.method = latest.method
                expected.port = latest.port
                expected.tier = latest.tier
                XCTAssertEqual(model.draftHost, expected)
                XCTAssertEqual(model.draftHostID, first.id)
                XCTAssertTrue(model.isCreatingHost)
                XCTAssertNil(model.editingHostID)
                XCTAssertNil(model.draftTestResultText)
                XCTAssertEqual(model.snapshot.hosts, initial.hosts, "manual detections remain draft-only")
                XCTAssertEqual(model.configuredHosts, configuredBeforeDetection, "the unsaved draft must not become a cloud input")
                let beforeSave = await runtime.currentSnapshot()
                XCTAssertEqual(beforeSave.hosts, initial.hosts)
                XCTAssertFalse(model.allowsLocalNetworkProbes)
                XCTAssertTrue(model.gatewayDetectionText?.contains("review and save the host") == true)

                model.addDraftHost()
                await model.waitForHostMutationCommits()

                let saved = await runtime.currentSnapshot()
                XCTAssertEqual(saved.hosts, initial.hosts + [expected], "Save must use the first identity and latest untouched endpoint")
                XCTAssertEqual(model.configuredHosts, saved.hosts)
                XCTAssertTrue(model.allowsLocalNetworkProbes)
            }
        }
    }

    func testRepeatedUnsavedGatewayDetectionsPreservePartialUserEndpointEdits() async throws {
        for editsAddress in [false, true] {
            for changesOnlyPort in [false, true] {
                try await withDetectedHostFixture(isStarlink: false, includesConfiguredHost: false) { model, runtime, detected in
                    let initial = await runtime.currentSnapshot()
                    let configuredBeforeDetection = model.configuredHosts
                    model.liveDisplay.updateSnapshot(initial)
                    model.allowsLocalNetworkProbes = false
                    var first = detected
                    first.method = .tcp
                    first.port = 80
                    model.presentDetectedGatewayDraft(first)
                    model.draftHostName = "My edited router"
                    if editsAddress {
                        model.draftHostAddress = "192.168.9.1"
                    } else {
                        model.draftNetworkTier = nil
                    }
                    if changesOnlyPort {
                        model.draftPort = 8443
                    } else {
                        model.draftMethod = .udp
                    }
                    var expected = model.draftHost
                    var coinciding = DefaultGatewayDetector.gatewayHost(
                        address: editsAddress ? expected.address : "192.168.2.1"
                    )
                    coinciding.method = expected.method
                    coinciding.port = expected.port
                    coinciding.tier = editsAddress ? .upstream : nil
                    XCTAssertNotEqual(coinciding.id, first.id)
                    model.draftTestResultText = "12ms"

                    // A new detector result may coincide with intentional edits;
                    // that coincidence must not transfer their ownership back.
                    model.presentDetectedGatewayDraft(coinciding)

                    if !editsAddress { expected.address = coinciding.address }
                    if editsAddress { expected.tier = coinciding.tier }
                    XCTAssertEqual(model.draftHost, expected)
                    XCTAssertNil(model.draftTestResultText, "the untouched address or tier still changed")
                    var latest = DefaultGatewayDetector.gatewayHost(address: "192.168.3.1")
                    latest.method = .https
                    latest.port = 443
                    latest.tier = .ispEdge
                    XCTAssertNotEqual(latest.id, first.id)
                    XCTAssertNotEqual(latest.id, coinciding.id)
                    model.draftTestResultText = "18ms"

                    model.presentDetectedGatewayDraft(latest)

                    if !editsAddress { expected.address = latest.address }
                    if editsAddress { expected.tier = latest.tier }
                    XCTAssertEqual(model.draftHost, expected, "method/port stay paired and user-owned address or tier survives")
                    XCTAssertEqual(model.draftHostID, first.id)
                    XCTAssertTrue(model.isCreatingHost)
                    XCTAssertNil(model.editingHostID)
                    XCTAssertNil(model.draftTestResultText)
                    XCTAssertEqual(model.snapshot.hosts, initial.hosts)
                    XCTAssertEqual(model.configuredHosts, configuredBeforeDetection)
                    XCTAssertFalse(model.allowsLocalNetworkProbes)
                    XCTAssertTrue(model.gatewayDetectionText?.contains("review and save the host") == true)
                    model.clearDraftHost()
                    XCTAssertNil(model.pendingDetectedGatewayDraftBaseline)
                    XCTAssertFalse(model.allowsLocalNetworkProbes)
                }
            }
        }
    }

    func testManualAndAutomaticGatewayDetectionsShareUntouchedDraftOwnership() async throws {
        try await withDetectedHostFixture(isStarlink: false) { model, runtime, configured in
            model.liveDisplay.updateSnapshot(await runtime.currentSnapshot())
            model.loadDraft(from: configured)
            model.draftHostName = "Unsaved router name"
            var manual = configured
            manual.address = "192.168.2.1"
            manual.method = .https
            manual.port = 443
            manual.tier = .ispEdge
            var automatic = configured
            automatic.address = "192.168.3.1"
            automatic.method = .udp
            automatic.port = 53
            automatic.tier = .upstream
            var latest = configured
            latest.address = "192.168.4.1"
            latest.method = .tcp
            latest.port = 8080
            model.presentDetectedGatewayDraft(manual)

            model.syncDefaultGatewayHost(automatic)
            await model.waitForHostMutationCommits()
            var expectedAutomatic = automatic
            expectedAutomatic.displayName = "Unsaved router name"
            XCTAssertEqual(model.draftHost, expectedAutomatic)

            model.presentDetectedGatewayDraft(latest)

            var expectedLatest = latest
            expectedLatest.displayName = "Unsaved router name"
            XCTAssertEqual(model.draftHost, expectedLatest)
            let committed = await runtime.currentSnapshot()
            XCTAssertEqual(committed.hosts, [automatic], "the later manual detection still requires Save")
        }
    }

    func testUnchangedAutomaticGatewayRefreshRestoresUntouchedManualDraftBeforeSave() async throws {
        for opensExistingEditor in [false, true] {
            try await withDetectedHostFixture(isStarlink: false) { model, runtime, configured in
                let initial = await runtime.currentSnapshot()
                model.liveDisplay.updateSnapshot(initial)
                model.allowsLocalNetworkProbes = true
                if opensExistingEditor {
                    model.loadDraft(from: configured)
                }
                var manual = DefaultGatewayDetector.gatewayHost(address: "192.168.2.1")
                manual.method = .https
                manual.port = 443
                manual.tier = .ispEdge
                model.presentDetectedGatewayDraft(manual)
                XCTAssertEqual(model.editingHostID, configured.id)
                XCTAssertEqual(model.draftHostAddress, manual.address)
                model.draftIntervalMilliseconds = 31_000
                model.draftNotificationPolicy = .enabled
                model.draftTestResultText = "12ms"
                var expected = configured
                expected.interval = .seconds(31)
                expected.notifications = .enabled
                var automatic = configured
                automatic.id = UUID()

                // The saved endpoint is still A, but the manual draft moved to B.
                model.syncDefaultGatewayHost(automatic)
                await model.waitForHostMutationCommits()

                XCTAssertEqual(model.draftHost, expected, "an unchanged saved host must still refresh detector-owned draft fields")
                XCTAssertNil(model.draftTestResultText, "the result for manual endpoint B no longer describes the draft")
                let beforeSave = await runtime.currentSnapshot()
                XCTAssertEqual(beforeSave.hosts, initial.hosts, "refreshing this draft must not change the committed host")
                XCTAssertEqual(beforeSave.primaryHost?.id, initial.primaryHost?.id)
                XCTAssertEqual(model.configuredHosts, initial.hosts)

                model.draftTestResultText = "18ms"
                model.syncDefaultGatewayHost(automatic)
                await model.waitForHostMutationCommits()
                XCTAssertEqual(model.draftHost, expected)
                XCTAssertEqual(model.draftTestResultText, "18ms", "a repeated unchanged endpoint preserves its current result")

                model.addDraftHost()
                await model.waitForHostMutationCommits()

                let saved = await runtime.currentSnapshot()
                XCTAssertEqual(saved.hosts, [expected], "Save must not restore the earlier manual endpoint B")
                XCTAssertEqual(model.configuredHosts, [expected])
                XCTAssertNil(model.editingHostID)
            }
        }
    }

    func testUnchangedAutomaticGatewayRefreshPreservesUserOwnedDraftFields() async throws {
        for editsEveryEndpointField in [false, true] {
            try await withDetectedHostFixture(isStarlink: false) { model, runtime, configured in
                model.liveDisplay.updateSnapshot(await runtime.currentSnapshot())
                model.allowsLocalNetworkProbes = true
                model.loadDraft(from: configured)
                var manual = DefaultGatewayDetector.gatewayHost(address: "192.168.2.1")
                manual.method = .https
                manual.port = 443
                manual.tier = .ispEdge
                model.presentDetectedGatewayDraft(manual)
                model.draftHostName = "My router"
                model.draftHostAddress = "192.168.9.1"
                model.draftPort = 8443
                if editsEveryEndpointField {
                    model.draftMethod = .tcp
                    model.draftNetworkTier = .upstream
                }
                var expected = model.draftHost
                if !editsEveryEndpointField {
                    expected.tier = configured.tier
                }
                model.draftTestResultText = "12ms"
                var automatic = configured
                automatic.id = UUID()

                model.syncDefaultGatewayHost(automatic)
                await model.waitForHostMutationCommits()

                XCTAssertEqual(model.draftHost, expected, "user-owned address and method/port survive while untouched tier follows the resolver")
                XCTAssertEqual(model.draftTestResultText, editsEveryEndpointField ? "12ms" : nil)
                let unchanged = await runtime.currentSnapshot()
                XCTAssertEqual(unchanged.hosts, [configured])
                XCTAssertEqual(model.configuredHosts, [configured])

                model.clearDraftHost()
                XCTAssertNil(model.editingHostID)
                XCTAssertNil(model.pendingDetectedGatewayDraftBaseline)
                let afterCancel = await runtime.currentSnapshot()
                XCTAssertEqual(afterCancel.hosts, [configured], "Cancel must leave the saved gateway untouched")
            }
        }
    }

    func testUnchangedAutomaticGatewayRefreshLeavesReplacementDraftUntouched() async throws {
        try await withDetectedHostFixture(isStarlink: false) { model, runtime, configured in
            model.liveDisplay.updateSnapshot(await runtime.currentSnapshot())
            model.allowsLocalNetworkProbes = true
            model.loadDraft(from: configured)
            var manual = configured
            manual.address = "192.168.2.1"
            model.presentDetectedGatewayDraft(manual)

            model.syncDefaultGatewayHost(configured)
            // Cancel and replace the editor before the queued observation runs.
            model.clearDraftHost()
            model.beginAddingHost()
            model.draftHostName = "New service"
            model.draftHostAddress = "new.example"
            model.draftTestResultText = "18ms"
            let replacement = model.draftHost
            await model.waitForHostMutationCommits()

            XCTAssertEqual(model.draftHost, replacement)
            XCTAssertTrue(model.isCreatingHost)
            XCTAssertNil(model.editingHostID)
            XCTAssertNil(model.pendingDetectedGatewayDraftBaseline)
            XCTAssertEqual(model.draftTestResultText, "18ms")
            let unchanged = await runtime.currentSnapshot()
            XCTAssertEqual(unchanged.hosts, [configured])
            XCTAssertEqual(model.configuredHosts, [configured])
        }
    }

    func testPendingManualGatewayDraftReconcilesAutomaticIdentityBeforeSave() async throws {
        for editsEndpoint in [false, true] {
            try await withDetectedHostFixture(isStarlink: false, includesConfiguredHost: false) { model, runtime, manual in
                let initial = await runtime.currentSnapshot()
                model.liveDisplay.updateSnapshot(initial)
                model.allowsLocalNetworkProbes = false
                model.presentDetectedGatewayDraft(manual)
                model.draftHostName = "My router"
                model.draftIntervalMilliseconds = 31_000
                model.draftNotificationPolicy = .enabled
                if editsEndpoint {
                    model.draftHostAddress = "192.168.9.1"
                    model.draftMethod = .tcp
                    model.draftPort = 8443
                    model.draftNetworkTier = .ispEdge
                }
                var expected = model.draftHost
                model.draftTestResultText = "12ms"
                XCTAssertEqual(model.snapshot.hosts, initial.hosts, "manual detection remains draft-only")
                XCTAssertFalse(model.allowsLocalNetworkProbes)
                var automatic = DefaultGatewayDetector.gatewayHost(address: "192.168.2.1")
                automatic.method = .udp
                automatic.port = 53
                automatic.tier = .upstream

                model.syncDefaultGatewayHost(automatic)
                await model.waitForHostMutationCommits()

                let detected = await runtime.currentSnapshot()
                XCTAssertEqual(detected.hosts, initial.hosts + [automatic], "automatic detection must not save the draft's name or settings")
                expected.id = automatic.id
                if !editsEndpoint {
                    expected.address = automatic.address
                    expected.method = automatic.method
                    expected.port = automatic.port
                    expected.tier = automatic.tier
                }
                XCTAssertEqual(model.draftHost, expected)
                XCTAssertEqual(model.editingHostID, automatic.id)
                XCTAssertEqual(model.draftTestResultText, editsEndpoint ? "12ms" : nil)

                model.addDraftHost()
                await model.waitForHostMutationCommits()
                let saved = await runtime.currentSnapshot()
                XCTAssertEqual(saved.hosts, initial.hosts + [expected], "renaming a pending draft must not leave a second gateway")
            }
        }
    }

    func testSameIDGatewaySaveKeepsAutomaticEndpointQueuedBeforeCommit() async throws {
        for usesManualDetection in [false, true] {
            try await assertSameIDGatewaySaveWhileDetectionQueued(
                usesManualDetection: usesManualDetection,
                automaticMatchesSaved: false
            )
        }
    }

    func testSameIDGatewaySaveUsesEqualAutomaticObservationAfterManualDraft() async throws {
        try await assertSameIDGatewaySaveWhileDetectionQueued(
            usesManualDetection: true,
            automaticMatchesSaved: true
        )
    }

    func testAutomaticGatewayRefreshKeepsPrimarySelectionIntent() async throws {
        for explicit in [false, true] {
            try await withDetectedHostFixture(isStarlink: false) { model, runtime, gateway in
                if explicit { await runtime.selectPrimaryHost(gateway.id) }
                var updated = gateway
                updated.address = "192.168.2.1"
                model.syncDefaultGatewayHost(updated)
                await model.waitForHostMutationCommits()
                let internet = HostConfig.defaultInternet
                await runtime.upsertHost(internet)
                let snapshot = await runtime.currentSnapshot()
                XCTAssertEqual(snapshot.primaryHost?.id, explicit ? gateway.id : internet.id)
            }
        }
    }

    func testManualGatewayDetectionKeepsUnsupportedMethodPortAndTierThroughSave() async throws {
        for method in ["quic", nil] {
            try await withDetectedHostFixture(isStarlink: false) { model, runtime, gateway in
                var saved = gateway.preservingForeignRawValues(
                    methodRawValue: method, tierRawValue: "mesh", notificationsRawValue: "digest"
                )
                saved.port = 1234
                await runtime.upsertHost(saved)
                model.liveDisplay.updateSnapshot(await runtime.currentSnapshot())
                var detected = gateway
                detected.address = "192.168.3.1"
                detected.method = .udp
                detected.port = 53
                model.presentDetectedGatewayDraft(detected)
                XCTAssertEqual(model.draftHost.preservedForeignMethodRawValue, method)
                XCTAssertEqual(model.draftHost.preservedForeignTierRawValue, "mesh")
                model.addDraftHost()
                await model.waitForHostMutationCommits()
                let committed = await runtime.currentSnapshot().hosts.first
                XCTAssertEqual(committed?.id, saved.id)
                XCTAssertEqual(committed?.address, detected.address)
                XCTAssertEqual(committed?.preservedForeignMethodRawValue, method)
                XCTAssertEqual(committed?.port, method == nil ? 53 : 1234)
                XCTAssertEqual(committed?.preservedForeignTierRawValue, "mesh")
                XCTAssertEqual(committed?.preservedForeignNotificationsRawValue, "digest")
            }
        }
    }

    func testAutomaticGatewayPreservesFutureMethodPortAndTier() async throws {
        for method in ["quic", nil] {
            try await withDetectedHostFixture(isStarlink: false) { model, runtime, gateway in
                var saved = gateway.preservingForeignRawValues(
                    methodRawValue: method, tierRawValue: "mesh", notificationsRawValue: "digest"
                )
                if method != nil { saved.port = 1234 }
                await runtime.upsertHost(saved)
                var observed = gateway
                observed.address = "192.168.2.1"
                observed.method = .udp
                observed.port = 53
                model.syncDefaultGatewayHost(observed)
                await model.waitForHostMutationCommits()
                let updated = await runtime.currentSnapshot().hosts.first
                XCTAssertEqual(updated?.preservedForeignTierRawValue, "mesh")
                XCTAssertEqual(updated?.preservedForeignNotificationsRawValue, "digest")
                if method != nil {
                    XCTAssertEqual(updated, saved)
                } else {
                    XCTAssertEqual(updated?.address, observed.address)
                    XCTAssertEqual(updated?.method, .udp)
                    XCTAssertEqual(updated?.port, 53)
                }
            }
        }
    }

    func testExplicitTCPSelectionSurvivesForeignGatewayRefresh() async throws {
        try await withDetectedHostFixture(isStarlink: false) { model, _, gateway in
            var foreign = gateway.preservingForeignMethodRawValue("quic")
            foreign.port = 443
            model.loadDraft(from: foreign)
            model.applyDraftMethod(.tcp)
            model.draftPort = 443
            var detected = gateway
            detected.method = .udp
            detected.port = 53
            model.updateDetectedHostDraftEndpoint(from: detected, replacing: foreign)
            XCTAssertEqual(model.draftHost.probeConfigurationMethodKey, PingMethod.tcp.rawValue)
            XCTAssertEqual(model.draftHost.port, 443)
        }
    }

    func testSameIDGatewaySavePreservesExplicitFallbackMethod() async throws {
        try await assertSameIDGatewaySaveWhileDetectionQueued(
            usesManualDetection: false,
            automaticMatchesSaved: false,
            editedEndpoint: "foreignMethod"
        )
    }

    func testSameIDGatewaySavePreservesPartialUserEndpointEdits() async throws {
        for editedEndpoint in ["address", "method", "port", "tier"] {
            try await assertSameIDGatewaySaveWhileDetectionQueued(
                usesManualDetection: true,
                automaticMatchesSaved: false,
                editedEndpoint: editedEndpoint
            )
        }
    }

    func testSameIDManualGatewaySaveWithoutNewAutomaticObservationKeepsManualEndpoint() async throws {
        try await assertSameIDGatewaySaveWhileDetectionQueued(
            usesManualDetection: true,
            automaticMatchesSaved: false,
            queuesAutomaticObservation: false,
            completesObservationBeforeDraft: true
        )
    }

    private func assertSameIDGatewaySaveWhileDetectionQueued(
        usesManualDetection: Bool,
        automaticMatchesSaved: Bool,
        editedEndpoint: String? = nil,
        queuesAutomaticObservation: Bool = true,
        completesObservationBeforeDraft: Bool = false
    ) async throws {
        try await withDetectedHostFixture(isStarlink: false, verifiesPersistedHosts: true) { model, runtime, configured in
            model.liveDisplay.updateSnapshot(await runtime.currentSnapshot())
            if completesObservationBeforeDraft {
                model.syncDefaultGatewayHost(configured)
                let completed = XCTestExpectation(description: "prior automatic observation completes")
                let prior = Task { @MainActor in
                    await model.waitForHostMutationCommits()
                    completed.fulfill()
                }
                let priorResult = await XCTWaiter.fulfillment(of: [completed], timeout: 2)
                prior.cancel()
                XCTAssertEqual(priorResult, .completed)
            }
            var manual = configured
            manual.address = "192.168.2.1"
            manual.method = .tcp
            manual.port = 80
            manual.tier = .ispEdge
            if editedEndpoint == "foreignMethod" {
                var foreign = configured.preservingForeignMethodRawValue("quic")
                foreign.port = 443
                model.loadDraft(from: foreign)
                model.applyDraftMethod(.tcp)
                model.draftPort = 443
            } else if usesManualDetection {
                model.presentDetectedGatewayDraft(manual)
            } else {
                model.loadDraft(from: configured)
            }
            XCTAssertEqual(model.editingHostID, configured.id)
            XCTAssertEqual(model.pendingDraftEnablesLocalNetworkProbes, usesManualDetection)
            model.draftHostName = "My queued router"
            model.draftIntervalMilliseconds = 31_000
            model.draftTimeoutMilliseconds = 1_500
            model.draftDegradedThresholdMilliseconds = 250
            model.draftDownAfterFailures = 5
            model.draftNotificationPolicy = .enabled
            model.draftDisplayColor = HostDisplayColor(red: 0.3, green: 0.5, blue: 0.7)
            if editedEndpoint == "address" {
                model.draftHostAddress = "192.168.9.1"
            }
            if editedEndpoint == "method" {
                model.draftMethod = .https
            }
            if editedEndpoint == "port" {
                model.draftPort = 8443
            }
            if editedEndpoint == "tier" {
                model.draftNetworkTier = nil
            }
            var expected = model.draftHost
            let gate = PresentationHostMutationGate()
            let entered = XCTestExpectation(description: "earlier gateway mutation is held")
            model.performAutomaticHostMutation { _ in
                entered.fulfill()
                await gate.wait()
            }
            let entryResult = await XCTWaiter.fulfillment(of: [entered], timeout: 2)
            XCTAssertEqual(entryResult, .completed)
            var automatic = configured
            if !automaticMatchesSaved {
                automatic.address = "192.168.3.1"
                automatic.method = .udp
                automatic.port = 53
                automatic.tier = .upstream
            }
            if queuesAutomaticObservation {
                model.syncDefaultGatewayHost(automatic)
                if editedEndpoint != "address" {
                    expected.address = automatic.address
                }
                if editedEndpoint != "method", editedEndpoint != "port", editedEndpoint != "foreignMethod" {
                    expected.method = automatic.method
                    expected.port = automatic.port
                }
                if editedEndpoint != "tier" {
                    expected.tier = automatic.tier
                }
            }
            model.draftTestResultText = "12ms"
            model.addDraftHost()
            XCTAssertNil(model.editingHostID)
            XCTAssertNil(model.draftTestResultText)
            // The fixture body cannot throw, and every assertion is nonfatal:
            // release even after an entry/behavior failure, including late entry.
            await gate.release()
            let completed = XCTestExpectation(description: "queued detection and Save finish")
            let completion = Task { @MainActor in
                await model.waitForHostMutationCommits()
                completed.fulfill()
            }
            let completionResult = await XCTWaiter.fulfillment(of: [completed], timeout: 2)
            completion.cancel()
            XCTAssertEqual(completionResult, .completed)
            let saved = await runtime.currentSnapshot()
            XCTAssertEqual(saved.hosts, [expected], "the queued Save must preserve current automatic endpoint ownership and all user edits")
            XCTAssertEqual(saved.hosts.map(\.id), [configured.id])
            XCTAssertEqual(model.configuredHosts, [expected])
        }
    }

    func testPendingGatewaySaveKeepsIdentityWhenAutomaticMutationHasNotStarted() async throws {
        try await assertPendingGatewaySaveWhileDetectionQueued(automaticBeforeDraft: false)
    }

    func testPendingGatewaySaveReconcilesAutomaticDetectionQueuedBeforeManualDraft() async throws {
        try await assertPendingGatewaySaveWhileDetectionQueued(automaticBeforeDraft: true)
    }

    func testCancelledPendingGatewayDraftDoesNotRebindAnUnrelatedEditor() async throws {
        try await withDetectedHostFixture(isStarlink: false, includesConfiguredHost: false) { model, runtime, manual in
            let initial = await runtime.currentSnapshot()
            model.liveDisplay.updateSnapshot(initial)
            model.presentDetectedGatewayDraft(manual)
            let automatic = DefaultGatewayDetector.gatewayHost(address: "192.168.2.1")
            model.syncDefaultGatewayHost(automatic)
            model.clearDraftHost()
            model.beginAddingHost()
            model.draftHostName = "Unrelated service"
            model.draftHostAddress = "8.8.8.8"
            let unrelatedDraft = model.draftHost

            await model.waitForHostMutationCommits()

            let detected = await runtime.currentSnapshot()
            XCTAssertEqual(detected.hosts, initial.hosts + [automatic])
            XCTAssertEqual(model.draftHost, unrelatedDraft)
            XCTAssertNil(model.editingHostID)
            XCTAssertTrue(model.isCreatingHost)
            XCTAssertFalse(model.pendingDraftEnablesLocalNetworkProbes)
        }
    }

    private func assertPendingGatewaySaveWhileDetectionQueued(automaticBeforeDraft: Bool) async throws {
        for editsEndpoint in [false, true] {
            try await withDetectedHostFixture(isStarlink: false, includesConfiguredHost: false) { model, runtime, manual in
                let initial = await runtime.currentSnapshot()
                model.liveDisplay.updateSnapshot(initial)
                let gate = PresentationHostMutationGate()
                let entered = expectation(description: "earlier host mutation is suspended")
                model.performAutomaticHostMutation { _ in
                    entered.fulfill()
                    await gate.wait()
                }
                await fulfillment(of: [entered], timeout: 2)
                var automatic = DefaultGatewayDetector.gatewayHost(address: "192.168.2.1")
                automatic.method = .udp
                automatic.port = 53
                automatic.tier = .upstream
                if automaticBeforeDraft {
                    model.syncDefaultGatewayHost(automatic)
                }
                model.presentDetectedGatewayDraft(manual)
                model.draftHostName = "My queued router"
                model.draftIntervalMilliseconds = 31_000
                model.draftNotificationPolicy = .enabled
                if editsEndpoint {
                    model.draftHostAddress = "192.168.9.1"
                    model.draftMethod = .tcp
                    model.draftPort = 8443
                    model.draftNetworkTier = .ispEdge
                }
                var expected = model.draftHost
                if !automaticBeforeDraft {
                    model.syncDefaultGatewayHost(automatic)
                }

                // Save clears the editor while both queued mutations still
                // wait on the gate. Completion cannot depend on an open draft.
                model.addDraftHost()
                XCTAssertNil(model.editingHostID)
                XCTAssertFalse(model.configuredHosts.contains { $0.id == manual.id }, "the unresolved optimistic identity must not become a cloud input")
                await gate.release()
                await model.waitForHostMutationCommits()

                expected.id = automatic.id
                if !editsEndpoint {
                    expected.address = automatic.address
                    expected.method = automatic.method
                    expected.port = automatic.port
                    expected.tier = automatic.tier
                }
                let saved = await runtime.currentSnapshot()
                XCTAssertEqual(saved.hosts, initial.hosts + [expected], "queued detection and Save must share the canonical identity without losing edits")
                XCTAssertEqual(model.configuredHosts, saved.hosts)
            }
        }
    }

    func testRepeatedManualGatewayDetectionsPreserveUserEditsThatMatchAnIntermediateDetection() async throws {
        for changesOnlyPort in [false, true] {
            try await withDetectedHostFixture(isStarlink: false) { model, runtime, configured in
                model.liveDisplay.updateSnapshot(await runtime.currentSnapshot())
                var first = configured
                first.address = "192.168.2.1"
                first.method = .https
                first.port = 443
                first.tier = .ispEdge
                model.presentDetectedGatewayDraft(first)
                model.draftHostAddress = "192.168.9.1"
                model.draftNetworkTier = nil
                if changesOnlyPort {
                    model.draftPort = 8443
                } else {
                    model.draftMethod = .udp
                }
                let edited = model.draftHost
                model.draftTestResultText = "12ms"

                // A coinciding detector result must not claim a field that
                // the user changed, including just one half of method/port.
                model.presentDetectedGatewayDraft(edited)
                var latest = configured
                latest.address = "192.168.3.1"
                model.presentDetectedGatewayDraft(latest)

                XCTAssertEqual(model.draftHost, edited)
                XCTAssertEqual(model.draftTestResultText, "12ms")
                XCTAssertEqual(model.snapshot.hosts, [configured])
            }
        }
    }

    func testReloadingGatewayDraftDiscardsPreviousDetectionOwnership() async throws {
        try await withDetectedHostFixture(isStarlink: false) { model, runtime, configured in
            model.liveDisplay.updateSnapshot(await runtime.currentSnapshot())
            var previousDetection = configured
            previousDetection.address = "192.168.2.1"
            previousDetection.method = .https
            previousDetection.port = 443
            previousDetection.tier = .ispEdge
            model.presentDetectedGatewayDraft(previousDetection)

            model.selectHostForEditing(configured.id)
            // These are now intentional edits in a freshly loaded draft,
            // despite matching the discarded draft's detector-owned values.
            model.draftHostAddress = previousDetection.address
            model.draftMethod = previousDetection.method
            model.draftPort = Int(previousDetection.port ?? 0)
            model.draftNetworkTier = previousDetection.tier
            let edited = model.draftHost
            model.draftTestResultText = "12ms"
            var latest = configured
            latest.address = "192.168.3.1"

            model.presentDetectedGatewayDraft(latest)

            XCTAssertEqual(model.draftHost, edited)
            XCTAssertEqual(model.draftTestResultText, "12ms")
        }
    }

    func testDetectedGatewayDoesNotReplaceAnotherServiceAtTheSameAddress() {
        let model = PingScopeModel()
        let admin = HostConfig(displayName: "Router admin", address: "192.168.1.1", method: .https, port: 443)
        model.liveDisplay.updateSnapshot(runtimeSnapshot(host: admin, latencyMilliseconds: 10))
        let detected = DefaultGatewayDetector.gatewayHost(address: admin.address)

        model.presentDetectedGatewayDraft(detected)

        XCTAssertEqual(model.draftHost.id, detected.id)
        XCTAssertNotEqual(model.draftHost.id, admin.id)
        XCTAssertEqual(model.snapshot.hosts, [admin])
    }

    func testGatewayRefreshUpdatesUntouchedEndpointFieldsAndPreservesUserEdits() async throws {
        try await withDetectedHostFixture(isStarlink: false) { model, _, configured in
            model.loadDraft(from: configured)
            model.draftHostName = "My router"
            model.draftMethod = .tcp
            model.draftPort = 8443
            let detected = DefaultGatewayDetector.gatewayHost(address: "192.168.2.1")
            model.draftTestResultText = "12ms"

            model.syncDefaultGatewayHost(detected)
            await model.waitForHostMutationCommits()

            XCTAssertEqual(model.draftHostName, "My router")
            XCTAssertEqual(model.draftHostAddress, detected.address)
            XCTAssertEqual(model.draftMethod, .tcp)
            XCTAssertEqual(model.draftPort, 8443)
            XCTAssertNil(model.draftTestResultText, "an endpoint change must invalidate the previous result")

            model.loadDraft(from: configured)
            model.draftHostAddress = "192.168.3.1"
            model.draftNetworkTier = nil
            let nextDetection = DefaultGatewayDetector.gatewayHost(address: "192.168.4.1")
            model.syncDefaultGatewayHost(nextDetection)
            await model.waitForHostMutationCommits()
            XCTAssertEqual(model.draftHostAddress, "192.168.3.1")
            XCTAssertNil(model.draftNetworkTier)
        }
    }

    func testStarlinkDetectionMatchesSecondDishBeforeMovingFirstDish() async throws {
        try await withDetectedHostFixture(isStarlink: true) { model, runtime, first in
            let second = HostConfig(displayName: "Second dish", address: "192.168.100.5", method: .starlink, port: first.port)
            await runtime.upsertHost(second)
            await runtime.selectPrimaryHost(second.id)
            var detected = HostConfig.defaultStarlinkDish
            detected.address = second.address
            model.syncStarlinkHost(detected)
            await model.waitForHostMutationCommits()
            let after = await runtime.currentSnapshot()
            XCTAssertEqual(after.hosts, [first, second])
            XCTAssertEqual(after.primaryHostID, second.id)
            XCTAssertTrue(after.primaryIsExplicit)
        }
    }

    func testStarlinkSyncLeavesAutomaticAndExplicitPrimaryOwnershipIntact() async throws {
        for explicit in [false, true] {
            try await withDetectedHostFixture(isStarlink: true, verifiesPersistedHosts: true) { model, runtime, dish in
                let other = HostConfig(displayName: "Second dish", address: "192.168.100.5", method: .starlink, port: dish.port)
                await runtime.upsertHost(other)
                await runtime.upsertHost(.defaultInternet)
                if explicit { await runtime.selectPrimaryHost(other.id) }
                let before = await runtime.currentSnapshot()
                var detected = dish
                detected.address = "192.168.100.3"
                model.syncStarlinkHost(detected)
                await model.waitForHostMutationCommits()
                let after = await runtime.currentSnapshot()
                XCTAssertTrue(after.hosts.contains(detected))
                XCTAssertEqual(after.primaryHostID, explicit ? other.id : before.primaryHostID)
                XCTAssertEqual(after.primaryIsExplicit, explicit)
            }
        }
    }

    func testStarlinkDetectionEnablesLocalNetworkForDetectedDish() {
        let oldAllowsLocalNetworkProbes = UserDefaults.standard.allowsLocalNetworkProbes
        defer {
            UserDefaults.standard.allowsLocalNetworkProbes = oldAllowsLocalNetworkProbes
        }
        let model = PingScopeModel()
        model.allowsLocalNetworkProbes = false

        model.reconcileStarlinkDetection(.detected(.defaultStarlinkDish), removeMissing: false)

        XCTAssertTrue(model.allowsLocalNetworkProbes)
    }

    func testStarlinkRedetectionPreservesEditedEndpointFields() async throws {
        try await withDetectedHostFixture(isStarlink: true) { model, _, dish in
            model.loadDraft(from: dish)
            model.draftHostAddress = "192.168.100.2"
            model.draftMethod = .tcp
            model.draftPort = 8443
            let edited = model.draftHost
            model.draftTestResultText = "12ms"
            var detected = dish
            detected.address = "192.168.100.3"

            model.syncStarlinkHost(detected)
            await model.waitForHostMutationCommits()

            XCTAssertEqual(model.draftHost, edited)
            XCTAssertEqual(model.draftTestResultText, "12ms")
        }
    }

    func testUnchangedStarlinkRedetectionPreservesDraftTestResult() async throws {
        try await withDetectedHostFixture(isStarlink: true) { model, _, dish in
            model.loadDraft(from: dish)
            model.draftTestResultText = "12ms"

            model.syncStarlinkHost(dish)
            await model.waitForHostMutationCommits()

            XCTAssertEqual(model.draftTestResultText, "12ms")
        }
    }

    func testStarlinkSaveKeepsLatestQueuedDetection() async throws {
        for observationCount in [1, 2] {
            try await withDetectedHostFixture(isStarlink: true, verifiesPersistedHosts: true) { model, runtime, configured in
                model.liveDisplay.updateSnapshot(await runtime.currentSnapshot())
                var expected = self.prepareStarlinkDraftForQueuedSave(model, host: configured)
                var detected = configured
                detected.address = "192.168.1.1"
                detected.port = 9000
                var observations = [detected]
                if observationCount == 2 {
                    detected.port = 9200
                    observations.append(detected)
                }
                expected.address = "192.168.1.1"
                expected.port = observationCount == 1 ? 9000 : 9200

                await self.commitStarlinkDraftBehindHeldMutation(model, observations: observations)

                let committed = await runtime.currentSnapshot()
                XCTAssertEqual(committed.hosts, [expected])
                XCTAssertEqual(model.configuredHosts, [expected])
            }
        }
    }

    func testStarlinkSavePreservesIntentionalEndpointFields() async throws {
        for editedField in ["address", "method", "port"] {
            try await withDetectedHostFixture(isStarlink: true, verifiesPersistedHosts: true) { model, runtime, configured in
                model.liveDisplay.updateSnapshot(await runtime.currentSnapshot())
                var expected = self.prepareStarlinkDraftForQueuedSave(model, host: configured)
                var detected = configured
                detected.address = "192.168.1.1"
                detected.port = 9000
                switch editedField {
                case "address":
                    model.draftHostAddress = "192.168.9.1"
                    expected.address = "192.168.9.1"
                    expected.port = 9000
                case "method":
                    model.draftMethod = .tcp
                    expected.address = "192.168.1.1"
                    expected.method = .tcp
                    expected.port = 9200
                default:
                    model.draftPort = 8443
                    expected.address = "192.168.1.1"
                    expected.port = 8443
                }

                await self.commitStarlinkDraftBehindHeldMutation(model, observations: [detected])

                let committed = await runtime.currentSnapshot()
                XCTAssertEqual(committed.hosts, [expected], "method and port are one user-owned endpoint pair")
                XCTAssertEqual(model.configuredHosts, [expected])
            }
        }
    }

    func testStarlinkDiscoveryPreservesUnrelatedHostNamedStarlink() async throws {
        try await withDetectedHostFixture(isStarlink: true, includesConfiguredHost: false) { model, runtime, dish in
            let custom = HostConfig(displayName: dish.displayName, address: "status.example", method: .https, port: 443)
            await runtime.upsertHost(custom)
            model.syncStarlinkHost(dish)
            await model.waitForHostMutationCommits()
            let snapshot = await runtime.currentSnapshot()
            XCTAssertTrue(snapshot.hosts.contains(custom))
            XCTAssertTrue(snapshot.hosts.contains(dish))
        }
    }

    func testStarlinkSaveReconcilesHostsMatchedByNameOrAddress() async throws {
        for matchesName in [false, true] {
            try await withDetectedHostFixture(isStarlink: true, verifiesPersistedHosts: true) { model, runtime, configured in
                var loaded = configured
                loaded.method = .tcp
                if !matchesName {
                    loaded.displayName = "Router status"
                    loaded.address = "192.168.1.1"
                    loaded.port = 9000
                }
                await runtime.upsertHost(loaded)
                model.liveDisplay.updateSnapshot(await runtime.currentSnapshot())
                var expected = self.prepareStarlinkDraftForQueuedSave(model, host: loaded)
                var detected = HostConfig.defaultStarlinkDish
                detected.address = "192.168.1.1"
                detected.port = 9000
                expected.address = "192.168.1.1"
                expected.method = .starlink
                expected.port = 9000

                await self.commitStarlinkDraftBehindHeldMutation(model, observations: [detected])

                let committed = await runtime.currentSnapshot()
                XCTAssertEqual(committed.hosts, [expected], "the detector's actual matched identity owns the observation")
                XCTAssertEqual(model.configuredHosts, [expected])
            }
        }
    }

    func testStarlinkSaveRecognizesEqualObservationAfterRuntimeChanged() async throws {
        try await withDetectedHostFixture(isStarlink: true, verifiesPersistedHosts: true) { model, runtime, configured in
            model.liveDisplay.updateSnapshot(await runtime.currentSnapshot())
            var expected = self.prepareStarlinkDraftForQueuedSave(model, host: configured)
            var current = configured
            current.address = "192.168.1.1"
            current.port = 9000
            expected.address = "192.168.1.1"
            expected.port = 9000

            // The earlier mutation updates runtime before its publication.
            // The queued detector then sees an equal endpoint; Save still
            // holds the editor's previous snapshot and must see that observation.
            await self.commitStarlinkDraftBehindHeldMutation(
                model,
                precedingHostUpdate: current,
                observations: [current]
            )

            let committed = await runtime.currentSnapshot()
            XCTAssertEqual(committed.hosts, [expected])
            XCTAssertEqual(model.configuredHosts, [expected])
        }
    }

    func testStarlinkEqualObservationBeforeSaveRefreshesOnlyUntouchedDraftFields() async throws {
        for editedField in ["none", "address", "method", "port"] {
            try await withDetectedHostFixture(isStarlink: true, verifiesPersistedHosts: true) { model, runtime, configured in
                model.liveDisplay.updateSnapshot(await runtime.currentSnapshot())
                var expected = self.prepareStarlinkDraftForQueuedSave(model, host: configured)
                var accepted = configured
                accepted.address = "192.168.1.1"
                accepted.port = 9000
                expected.address = accepted.address
                expected.port = accepted.port
                switch editedField {
                case "address":
                    model.draftHostAddress = "192.168.9.1"
                    expected.address = "192.168.9.1"
                case "method":
                    model.draftMethod = .tcp
                    expected.method = .tcp
                    expected.port = configured.port
                case "port":
                    model.draftPort = 8443
                    expected.port = 8443
                default:
                    break
                }

                // An accepted runtime update does not reload the open draft.
                // Detection finishes before Save, so Save captures its new token.
                await runtime.upsertHost(accepted)
                model.syncStarlinkHost(accepted)
                await self.waitForPresentationHostMutations(model)

                XCTAssertEqual(model.draftHost, expected, "the completed equal observation must refresh the open draft")
                XCTAssertNil(model.draftTestResultText)
                model.addDraftHost()
                await self.waitForPresentationHostMutations(model)

                let committed = await runtime.currentSnapshot()
                XCTAssertEqual(committed.hosts, [expected])
                XCTAssertEqual(model.configuredHosts, [expected])
            }
        }
    }

    func testStarlinkSaveWithoutNewObservationPreservesCapturedEndpoint() async throws {
        for completesPriorObservation in [false, true] {
            try await withDetectedHostFixture(isStarlink: true, verifiesPersistedHosts: true) { model, runtime, configured in
                if completesPriorObservation {
                    model.syncStarlinkHost(configured)
                    await self.waitForPresentationHostMutations(model)
                }
                model.liveDisplay.updateSnapshot(await runtime.currentSnapshot())
                let expected = self.prepareStarlinkDraftForQueuedSave(model, host: configured)
                var current = configured
                current.address = "192.168.1.1"
                current.port = 9000

                await self.commitStarlinkDraftBehindHeldMutation(
                    model,
                    precedingHostUpdate: current,
                    observations: []
                )

                let committed = await runtime.currentSnapshot()
                XCTAssertEqual(committed.hosts, [expected], "only a new completed detection may adopt the current endpoint")
                XCTAssertEqual(model.configuredHosts, [expected])
            }
        }
    }

    func testStarlinkSaveRetainsObservationWhenAnotherHostMatchesLater() async throws {
        try await withDetectedHostFixture(isStarlink: true, verifiesPersistedHosts: true) { model, runtime, configured in
            var loaded = configured
            loaded.address = "192.168.1.1"
            let earlier = HostConfig(displayName: "Router status", address: "192.168.1.1", method: .tcp, port: 9000)
            let initial = SharedHostStoreState(hosts: [earlier, loaded], primaryHostID: loaded.id)
            _ = await runtime.reconcileAcceptedHostState(initial)
            model.liveDisplay.updateSnapshot(await runtime.currentSnapshot())
            var expectedSaved = self.prepareStarlinkDraftForQueuedSave(model, host: loaded)
            let first = HostConfig.defaultStarlinkDish
            var second = HostConfig.defaultStarlinkDish
            second.address = "192.168.1.1"
            second.port = 9000
            expectedSaved.address = "192.168.100.1"
            var expectedEarlier = earlier
            expectedEarlier.method = .starlink

            await self.commitStarlinkDraftBehindHeldMutation(model, observations: [first, second])

            let committed = await runtime.currentSnapshot()
            XCTAssertEqual(committed.hosts, [expectedEarlier, expectedSaved])
            XCTAssertEqual(model.configuredHosts, [expectedEarlier, expectedSaved])
        }
    }

    func testStarlinkSaveIgnoresObservationForDifferentHost() async throws {
        try await withDetectedHostFixture(isStarlink: true, verifiesPersistedHosts: true) { model, runtime, configured in
            let unrelated = HostConfig(displayName: "Web server", address: "example.net", method: .tcp, port: 443)
            await runtime.upsertHost(unrelated)
            model.liveDisplay.updateSnapshot(await runtime.currentSnapshot())
            let expectedSaved = self.prepareStarlinkDraftForQueuedSave(model, host: unrelated)
            var detected = configured
            detected.address = "192.168.1.1"
            detected.port = 9000

            await self.commitStarlinkDraftBehindHeldMutation(model, observations: [detected])

            let committed = await runtime.currentSnapshot()
            XCTAssertEqual(committed.hosts, [detected, expectedSaved])
            XCTAssertEqual(model.configuredHosts, [detected, expectedSaved])
        }
    }

    private func prepareStarlinkDraftForQueuedSave(_ model: PingScopeModel, host: HostConfig) -> HostConfig {
        model.loadDraft(from: host)
        model.draftHostName = "My saved endpoint"
        model.draftNetworkTier = .upstream
        model.draftIntervalMilliseconds = 31_000
        model.draftTimeoutMilliseconds = 1_500
        model.draftDegradedThresholdMilliseconds = 250
        model.draftDownAfterFailures = 5
        model.draftNotificationPolicy = .enabled
        model.draftDisplayColor = HostDisplayColor(red: 0.3, green: 0.5, blue: 0.7)
        model.draftTestResultText = "12ms"
        return model.draftHost
    }

    private func commitStarlinkDraftBehindHeldMutation(
        _ model: PingScopeModel,
        precedingHostUpdate: HostConfig? = nil,
        observations: [HostConfig]
    ) async {
        let gate = PresentationHostMutationGate()
        let entered = XCTestExpectation(description: "earlier Starlink mutation is held")
        model.performAutomaticHostMutation { runtime in
            if let precedingHostUpdate {
                await runtime.upsertHost(precedingHostUpdate)
            }
            entered.fulfill()
            await gate.wait()
        }
        let entryResult = await XCTWaiter.fulfillment(of: [entered], timeout: 2)
        XCTAssertEqual(entryResult, .completed)
        for observed in observations {
            model.syncStarlinkHost(observed)
        }
        model.addDraftHost()
        XCTAssertNil(model.editingHostID)
        XCTAssertNil(model.draftTestResultText)
        // Nonthrowing assertions cannot bypass release, including on timeout
        // before the held operation enters the gate.
        await gate.release()
        await waitForPresentationHostMutations(model)
    }

    private func waitForPresentationHostMutations(_ model: PingScopeModel) async {
        let completed = XCTestExpectation(description: "owned host mutations finish")
        let completion = Task { @MainActor in
            await model.waitForHostMutationCommits()
            completed.fulfill()
        }
        let result = await XCTWaiter.fulfillment(of: [completed], timeout: 2)
        completion.cancel()
        XCTAssertEqual(result, .completed)
    }

    func testQueuedDetectionsKeepUntouchedDraftAlignedWithCommittedEndpoint() async throws {
        for isStarlink in [false, true] {
            for returnsToOriginal in [false, true] {
                try await withDetectedHostFixture(isStarlink: isStarlink) { model, runtime, configured in
                    model.loadDraft(from: configured)
                    model.draftHostName = "Unsaved name"
                    model.draftIntervalMilliseconds = 31_000
                    var first = configured
                    first.address = "192.168.2.1"
                    var latest = configured
                    latest.address = returnsToOriginal ? configured.address : "192.168.3.1"

                    // Both detections enqueue before the main actor yields, so
                    // neither can observe the first runtime commit yet.
                    if isStarlink {
                        model.syncStarlinkHost(first)
                        model.syncStarlinkHost(latest)
                    } else {
                        model.syncDefaultGatewayHost(first)
                        model.syncDefaultGatewayHost(latest)
                    }
                    await model.waitForHostMutationCommits()

                    let committed = await runtime.currentSnapshot()
                    XCTAssertEqual(committed.hosts.map(\.id), [configured.id])
                    XCTAssertEqual(committed.hosts.first?.address, latest.address)
                    XCTAssertEqual(committed.hosts.first?.interval, configured.interval)
                    XCTAssertEqual(model.draftHostAddress, latest.address)
                    XCTAssertEqual(model.draftHostName, "Unsaved name")
                    XCTAssertEqual(model.draftIntervalMilliseconds, 31_000)

                    model.addDraftHost()
                    await model.waitForHostMutationCommits()
                    let saved = await runtime.currentSnapshot()
                    XCTAssertEqual(saved.hosts.first?.address, latest.address, "Save must not restore an older detection")
                }
            }
        }
    }

    func testQueuedDetectionsPreserveEndpointEditsMadeBeforeCommit() async throws {
        for isStarlink in [false, true] {
            try await withDetectedHostFixture(isStarlink: isStarlink) { model, runtime, configured in
                model.loadDraft(from: configured)
                var first = configured
                first.address = "192.168.2.1"
                var latest = configured
                latest.address = "192.168.3.1"
                if isStarlink {
                    model.syncStarlinkHost(first)
                    model.syncStarlinkHost(latest)
                } else {
                    model.syncDefaultGatewayHost(first)
                    model.syncDefaultGatewayHost(latest)
                }
                model.draftHostAddress = "192.168.9.1"
                model.draftMethod = .tcp
                model.draftPort = 8443
                await model.waitForHostMutationCommits()

                let committed = await runtime.currentSnapshot()
                XCTAssertEqual(committed.hosts.first?.address, latest.address)
                XCTAssertEqual(model.draftHostAddress, "192.168.9.1")
                XCTAssertEqual(model.draftMethod, .tcp)
                XCTAssertEqual(model.draftPort, 8443)
            }
        }
    }

    private func withDetectedHostFixture(
        isStarlink: Bool,
        includesConfiguredHost: Bool = true,
        verifiesPersistedHosts: Bool = false,
        _ body: @MainActor (PingScopeModel, PingRuntime, HostConfig) async -> Void
    ) async throws {
        let previous = UserDefaults.standard.allowsLocalNetworkProbes
        defer { UserDefaults.standard.allowsLocalNetworkProbes = previous }
        let suite = "QueuedDetectedHostTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        var configured = isStarlink
            ? HostConfig.defaultStarlinkDish
            : DefaultGatewayDetector.gatewayHost(address: "192.168.1.1")
        configured.interval = .seconds(23)
        let initialHosts = includesConfiguredHost ? [configured] : [HostConfig.defaultInternet]
        let sharedStore = UserDefaultsSharedHostStore(defaults: defaults, legacyPlatform: .macOS)
        try sharedStore.save(SharedHostStoreState(hosts: initialHosts, primaryHostID: initialHosts.first?.id))
        let runtime = PingRuntime(
            hostStore: HostStore(defaultHosts: initialHosts, primaryHostID: initialHosts.first?.id),
            scheduler: MeasurementScheduler(probeFactory: PresentationNoopProbeFactory())
        )
        let model = PingScopeModel(
            cloudSyncDefaultsSuiteName: suite,
            runtimeOverride: runtime,
            historyDatabaseURL: directory.appendingPathComponent("History.sqlite")
        )
        await body(model, runtime, configured)
        if verifiesPersistedHosts {
            let committed = await runtime.currentSnapshot()
            XCTAssertEqual(sharedStore.load().state?.hosts, committed.hosts)
        }
        await runtime.stop()
    }

    private func runtimeSnapshot(
        host: HostConfig,
        latencyMilliseconds: Double,
        isFailure: Bool = false
    ) -> RuntimeSnapshot {
        let result: PingResult
        if isFailure {
            result = PingResult.failure(
                hostID: host.id,
                reason: .timeout,
                timestamp: Date(timeIntervalSince1970: latencyMilliseconds)
            ).withHostMetadata(from: host)
        } else {
            result = PingResult.success(
                hostID: host.id,
                latency: .milliseconds(latencyMilliseconds),
                timestamp: Date(timeIntervalSince1970: latencyMilliseconds)
            ).withHostMetadata(from: host)
        }
        var health = HostHealth(hostID: host.id)
        health.ingest(result)
        var series = SampleSeries(hostID: host.id)
        series.append(result)
        return RuntimeSnapshot(
            hosts: [host],
            primaryHostID: host.id,
            healthByHost: [host.id: health],
            samplesByHost: [host.id: series]
        )
    }
}

private struct PresentationNoopProbeFactory: ProbeFactory {
    func makeProbe(for method: PingMethod) async -> any PingProbe {
        PresentationNoopProbe()
    }
}

private struct PresentationNoopProbe: PingProbe {
    func measure(_ host: HostConfig) async -> PingResult {
        .failure(hostID: host.id, reason: .cancelled)
    }
}

private actor PresentationHostMutationGate {
    private var isReleased = false
    private var continuation: CheckedContinuation<Void, Never>?

    func wait() async {
        guard !isReleased else { return }
        await withCheckedContinuation { continuation = $0 }
    }

    func release() {
        isReleased = true
        continuation?.resume()
        continuation = nil
    }
}
