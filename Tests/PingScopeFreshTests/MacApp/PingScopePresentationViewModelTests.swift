import Combine
import Security
import XCTest
@testable import PingScope
import PingScopeCore
import PingScopeCloudSync

@MainActor
final class PingScopePresentationViewModelTests: XCTestCase {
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

    func testLiveSharingAndDiagnosticsUseIndependentWindows() async throws {
        let hosts = (1...11).map { HostConfig(displayName: "Host \($0)", address: "192.0.2.\($0)") }
        let host = hosts[0]
        let now = Date()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = SQLiteHistoryStore(url: directory.appendingPathComponent("history.sqlite"))
        let saved = PingResult.success(hostID: host.id, latency: .milliseconds(99), timestamp: now.addingTimeInterval(-10))
        try await store.appendAndWait([saved])
        let runtime = PingRuntime(
            hostStore: HostStore(defaultHosts: hosts),
            scheduler: MeasurementScheduler(probeFactory: PresentationNoopProbeFactory()),
            historyStore: store
        )
        let model = PingScopeModel(runtimeForTesting: runtime)
        var series: [UUID: SampleSeries] = [:]
        for item in hosts {
            var buffer = SampleSeries(hostID: item.id)
            buffer.append(.failure(hostID: item.id, reason: .timeout, timestamp: now.addingTimeInterval(-4)))
            for offset in 1...3 {
                buffer.append(.success(hostID: item.id, latency: .milliseconds(12), timestamp: now.addingTimeInterval(Double(offset - 4))))
            }
            series[item.id] = buffer
        }
        model.liveDisplay.updateSnapshot(RuntimeSnapshot(
            hosts: hosts, primaryHostID: host.id, healthByHost: [:], samplesByHost: series
        ))
        model.selectedRange = .oneMinute
        model.selectedRange = .live
        let single = await model.shareGraphPresentation(options: .init(scope: .singleHost, range: .live, appearance: .light, includesTable: true))
        XCTAssertEqual(single.sampleRows.map(\.id), model.displayPresentation.recentVisibleSamples.map(\.id))
        XCTAssertEqual(single.stats.transmitted, 3)
        XCTAssertEqual(model.recentDiagnosticFailures.count, 1)
        let all = await model.shareGraphPresentation(options: .init(scope: .allHosts, range: .live, appearance: .light, includesTable: true))
        XCTAssertNil(single.tableNotice)
        XCTAssertEqual(all.sampleRows.count, 33)
        XCTAssertEqual(all.stats.transmitted, 33)
        XCTAssertEqual(all.tableRows.count, 30)
        XCTAssertEqual(all.tableNotice, "Showing the newest 30 of 33 attempts")
        XCTAssertEqual(Set(all.sampleRows.compactMap(\.hostName)), Set(hosts.map(\.displayName)))
        XCTAssertTrue(model.displayPresentation.visibleHistorySamples.isEmpty)
        model.selectedRange = .oneMinute
        for _ in 0..<100 where model.displayPresentation.visibleHistorySamples.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(model.displayPresentation.visibleHistorySamples.map(\.id), [saved.id])
    }

    func testSimultaneousFailuresHaveDistinctBandsWithinPlot() {
        let bands = (0..<4).map { MultiHostLatencyGraphData.failureBand(index: $0, count: 4, height: 100) }
        XCTAssertEqual(bands, [20...40, 40...60, 60...80, 80...100])
        let last = MultiHostLatencyGraphData.failureBand(index: 19, count: 20, height: 30)
        XCTAssertEqual(last, 27...30)
    }

    func testLiveGraphAlignsPartialHostsAndCountsTheirFailures() {
        let primary = HostConfig(displayName: "Primary", address: "192.0.2.1")
        let peer = HostConfig(displayName: "Peer", address: "192.0.2.2")
        let first = LatencyGraphPoint(index: 0, latencyMilliseconds: 12)
        XCTAssertEqual(first.xPosition(sampleCount: 1, width: 100), 98)
        var full = SampleSeries(hostID: primary.id)
        for _ in 0..<3 { full.append(.success(hostID: primary.id, latency: .milliseconds(10))) }
        var partial = SampleSeries(hostID: peer.id)
        partial.append(.failure(hostID: peer.id, reason: .timeout))
        let snapshot = RuntimeSnapshot(
            hosts: [primary, peer], primaryHostID: primary.id, healthByHost: [:],
            samplesByHost: [primary.id: full, peer.id: partial]
        )
        for range in [TimeRange.live, .oneMinute] {
            let display = PingScopeDisplayPresentation(
                snapshot: snapshot, selectedRange: range, visibleHistorySamples: [],
                includesAllHosts: true, presenter: DisplayStatePresenter()
            )
            XCTAssertEqual(display.graphStats(showsAllHosts: true).lossPercent, 25)
            XCTAssertEqual(display.graphStats(showsAllHosts: false).lossPercent, 0)
            let series = display.allHostsGraphData.drawableSeries.last
            XCTAssertEqual(series?.points.first?.index, range == .live ? 2 : 0)
            XCTAssertEqual(series?.sampleCount, range == .live ? 3 : 1)
        }
    }

    func testLiveDisplayLimitsEachHostAndSeparatesPingsAcrossLoss() {
        let host = HostConfig(displayName: "Primary", address: "1.1.1.1")
        let peer = HostConfig(displayName: "Peer", address: "8.8.8.8")
        let now = Date(timeIntervalSince1970: 500)
        var primary = SampleSeries(hostID: host.id)
        var secondary = SampleSeries(hostID: peer.id)
        for index in 0..<4 {
            let date = now.addingTimeInterval(Double(index - 3) * 40)
            primary.append(index == 2
                ? .failure(hostID: host.id, reason: .timeout, timestamp: date)
                : .success(hostID: host.id, latency: .milliseconds(10), timestamp: date))
            secondary.append(.success(hostID: peer.id, latency: .milliseconds(5), timestamp: date))
        }
        let snapshot = RuntimeSnapshot(
            hosts: [host, peer], primaryHostID: host.id, healthByHost: [:],
            samplesByHost: [host.id: primary, peer.id: secondary]
        )
        let display = PingScopeDisplayPresentation(
            snapshot: snapshot, selectedRange: .live, visibleHistorySamples: primary.samples,
            includesAllHosts: true, presenter: DisplayStatePresenter(), now: now
        )
        XCTAssertEqual(display.visibleSamples, Array(primary.samples.suffix(3)))
        XCTAssertEqual(display.recentVisibleSamples, Array(primary.samples.suffix(3).reversed()))
        XCTAssertEqual(display.primaryStats.received, 2)
        XCTAssertEqual(display.allHostGraphSeries.map { $0.samples.count }, [3, 3])
        let segments = display.primaryGraphData.smoothedPathSegments(size: CGSize(width: 100, height: 40))
        XCTAssertEqual(segments.map { $0.points.count }, [1, 1])
        XCTAssertNil(PingScopeModel.visibleHistorySampleLimit(for: .live))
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
