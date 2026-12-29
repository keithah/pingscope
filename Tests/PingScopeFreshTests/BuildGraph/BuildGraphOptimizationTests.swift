import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif
import XCTest

final class BuildGraphOptimizationTests: XCTestCase {
    func testIOSExplicitHostSaveQueuesOnlyItsPersistedHostThroughTheReservationChain() throws {
        let source = try String(
            contentsOf: try repositoryRoot().appendingPathComponent("Sources/PingScopeiOSApp/PingScopeIOSApp.swift"),
            encoding: .utf8
        )
        let saveStart = try XCTUnwrap(source.range(of: "func saveHost(_ host: HostConfig)"))
        let saveEnd = try XCTUnwrap(source.range(of: "func deleteHost(_ hostID:", range: saveStart.upperBound..<source.endIndex))
        let save = source[saveStart.lowerBound..<saveEnd.lowerBound]
        XCTAssertTrue(save.contains("enqueueCloudHostEdit(id: normalizedHost.id, in: persisted.hosts)"), "only the resolved saved host is a new edit")
        XCTAssertFalse(save.contains("reserveHostEdits("), "saveHost must not re-reserve its complete hosts snapshot")
        XCTAssertFalse(save.contains("uploadHosts("))

        let helperStart = try XCTUnwrap(source.range(of: "private func enqueueCloudHostEdit("))
        let helperEnd = try XCTUnwrap(source.range(of: "private func persistLocalHostState(", range: helperStart.upperBound..<source.endIndex))
        let helper = source[helperStart.lowerBound..<helperEnd.lowerBound]
        XCTAssertNotNil(helper.range(of: #"reserveHostEdits\(\s*\[savedHost\], modifiedAt: uploadModifiedAt, snapshotOrder: uploadSnapshotOrder"#, options: .regularExpression))
        XCTAssertNotNil(helper.range(of: #"uploadHosts\(\s*\[savedHost\], modifiedAt: uploadModifiedAt, snapshotOrder: uploadSnapshotOrder"#, options: .regularExpression))
        XCTAssertTrue(helper.contains("cloudHostMutations.enqueuePersistedEdit(id: id, in: persistedHosts)"))
        XCTAssertTrue(source.range(of: #"cloudHostMutations\.enqueue\s*\{\s*await cloudSyncService\.markHostDeletion"#, options: .regularExpression) != nil,
                      "tombstones must use the same queue as host edits")
    }

    func testIOSAutomaticGatewayPersistenceQueuesOnlyTheResolvedUpdatedOrCreatedHost() throws {
        let source = try String(
            contentsOf: try repositoryRoot().appendingPathComponent("Sources/PingScopeiOSApp/PingScopeIOSApp.swift"),
            encoding: .utf8
        )
        let start = try XCTUnwrap(source.range(of: "private func refreshDefaultGatewayHost("))
        let end = try XCTUnwrap(source.range(of: "private var defaultGatewayHostIndex:", range: start.upperBound..<source.endIndex))
        let gateway = source[start.lowerBound..<end.lowerBound]
        let updatedStart = try XCTUnwrap(gateway.range(of: "case let .updated(index, previousAddress):"))
        let createdStart = try XCTUnwrap(gateway.range(of: "case .created:"))
        let updated = gateway[updatedStart.lowerBound..<createdStart.lowerBound]
        let created = gateway[createdStart.lowerBound..<gateway.endIndex]
        XCTAssertNotNil(updated.range(of: #"let persisted = persistHostSelection\(selectedHostID: update\.selectedHostID\)\s*guard let savedGateway = enqueueCloudHostEdit\(id: updatedHost\.id, in: persisted\.hosts\)"#, options: .regularExpression), "reserve the persisted gateway before awaiting its lifecycle reconciliation")
        XCTAssertEqual(created.components(separatedBy: "enqueueCloudHostEdit(id: createdHost.id, in: persisted.hosts)").count - 1, 2,
                       "both all-host and focused creation paths must resolve the persisted host")
        XCTAssertTrue(created.contains("let persisted = persistHostSelection(selectedHostID: update.selectedHostID)"))
        XCTAssertTrue(created.contains("let persisted = persistLocalHostState(selectedHostID: createdHost.id, hostScope: .focused)"))
        let nonmutating = gateway[gateway.startIndex..<updatedStart.lowerBound]
        XCTAssertFalse(nonmutating.contains("enqueueCloudHostEdit("), "unchanged/unavailable detection is not a local edit")
    }

    func testMediumAndLargeWidgetsShipFiveHostKeyAndIndependentIdentityColoredSeries() throws {
        let root = try repositoryRoot()
        let components = try String(
            contentsOf: root.appendingPathComponent("PingScopeWidget/Views/WidgetComponents.swift"),
            encoding: .utf8
        )
        let medium = try String(
            contentsOf: root.appendingPathComponent("PingScopeWidget/Views/MediumWidgetView.swift"),
            encoding: .utf8
        )
        let large = try String(
            contentsOf: root.appendingPathComponent("PingScopeWidget/Views/LargeWidgetView.swift"),
            encoding: .utf8
        )
        let widgetData = try String(
            contentsOf: root.appendingPathComponent("PingScopeWidget/WidgetData.swift"),
            encoding: .utf8
        )
        let widgetSnapshotData = try String(
            contentsOf: root.appendingPathComponent("Sources/PingScopeExtensionSupport/WidgetSnapshotData.swift"),
            encoding: .utf8
        )
        let keyStart = try XCTUnwrap(components.range(of: "struct WidgetHostKey"))
        let graphStart = try XCTUnwrap(
            components.range(
                of: "struct WidgetMultiHostLatencyGraph",
                range: keyStart.upperBound..<components.endIndex
            )
        )
        let colorExtensionStart = try XCTUnwrap(
            components.range(
                of: "private extension WidgetGraphDisplayColor",
                range: graphStart.upperBound..<components.endIndex
            )
        )
        let keySource = components[keyStart.lowerBound..<graphStart.lowerBound]
        let graphSource = components[graphStart.lowerBound..<colorExtensionStart.lowerBound]

        XCTAssertTrue(components.contains("struct WidgetHostKey"))
        XCTAssertTrue(components.contains("struct WidgetMultiHostLatencyGraph"))
        XCTAssertTrue(components.contains("ForEach(presentation.series"))
        XCTAssertTrue(components.contains("series.displayColor"))
        XCTAssertTrue(components.contains("presentation.timeWindow"))
        XCTAssertTrue(components.contains("presentation.latencyScale"))
        XCTAssertTrue(medium.contains("WidgetHostKey(presentation:"))
        XCTAssertTrue(medium.contains("WidgetMultiHostLatencyGraph(presentation:"))
        XCTAssertFalse(medium.contains("snapshot.hosts.prefix(3)"))
        XCTAssertTrue(large.contains("WidgetHostKey(presentation:"))
        XCTAssertTrue(large.contains("WidgetMultiHostLatencyGraph(presentation:"))
        XCTAssertTrue(large.contains("WidgetLargeFamilyLayout(hostCount:"))
        XCTAssertTrue(large.contains("presentation.legend.prefix(layout.detailRowCount)"))
        XCTAssertTrue(keySource.contains(".accessibilityLabel(\"\\(entry.displayName),"))
        XCTAssertFalse(keySource.contains(".accessibilityLabel(presentation.accessibilityLabel)"))
        XCTAssertTrue(graphSource.contains(".accessibilityLabel(presentation.accessibilityLabel)"))
        XCTAssertFalse(widgetData.contains("struct WidgetSnapshotData"))
        XCTAssertTrue(widgetSnapshotData.contains("displayColor: $0.displayColor?.validated.map"))
        XCTAssertTrue(components.contains("entry.latencyIdentityColor"))
    }

    func testHostEditorsShipCustomAndAutomaticColorControls() throws {
        let root = try repositoryRoot()
        let iosDraft = try String(
            contentsOf: root.appendingPathComponent("Sources/PingScopeiOS/PingScopeIOSHostDraft.swift"),
            encoding: .utf8
        )
        let iosEditor = try String(
            contentsOf: root.appendingPathComponent("Sources/PingScopeiOS/PingScopeIOSHostEditorView.swift"),
            encoding: .utf8
        )
        let macModel = try String(
            contentsOf: root.appendingPathComponent("Sources/PingScopeApp/PingScopeModel.swift"),
            encoding: .utf8
        )
        let macEditor = try String(
            contentsOf: root.appendingPathComponent("Sources/PingScopeApp/SettingsRootView+Hosts.swift"),
            encoding: .utf8
        )
        let colorBinding = try String(
            contentsOf: root.appendingPathComponent("Sources/PingScopeCore/HostDisplayColor.swift"),
            encoding: .utf8
        )
        let iosApp = try String(
            contentsOf: root.appendingPathComponent("Sources/PingScopeiOSApp/PingScopeIOSApp.swift"),
            encoding: .utf8
        )
        let iosSessionModel = try String(
            contentsOf: root.appendingPathComponent("Sources/PingScopeiOS/PingScopeIOSAppSessionModel.swift"),
            encoding: .utf8
        )

        XCTAssertTrue(iosDraft.contains("var displayColor: HostDisplayColor?"))
        XCTAssertTrue(iosDraft.contains("var usesAutomaticDisplayColor: Bool"))
        XCTAssertTrue(iosEditor.contains("ColorPicker(\"Host Color\", selection:"))
        XCTAssertTrue(iosEditor.contains("Button(\"Use Automatic Color\")"))
        XCTAssertTrue(iosEditor.contains("colorEditor.selectOpaqueSRGB"))
        XCTAssertTrue(macModel.contains("var draftDisplayColor: HostDisplayColor?"))
        XCTAssertTrue(macEditor.contains("ColorPicker(\"Host Color\", selection:"))
        XCTAssertTrue(macEditor.contains("Button(\"Use Automatic Color\")"))
        XCTAssertTrue(macEditor.contains("editor.selectOpaqueSRGB"))
        XCTAssertTrue(colorBinding.contains("struct HostDisplayColorEditorBinding"))
        XCTAssertTrue(colorBinding.contains("color.converted(to: colorSpace"))
        XCTAssertTrue(iosApp.contains("sessionModel.reconcileFocusedHostEdit"))
        XCTAssertTrue(iosApp.contains("let wasExistingHost = hosts.contains"))
        XCTAssertFalse(iosApp.contains("let previousHost = hosts.first { $0.id == normalizedHost.id }"))
        XCTAssertTrue(iosSessionModel.contains("let currentHost = await controller.snapshot().host"))
    }

    func testIOSConnectivityTipsShippingWiring() throws {
        let root = try repositoryRoot()
        let appSource = try String(
            contentsOf: root.appendingPathComponent("Sources/PingScopeiOSApp/PingScopeIOSApp.swift"),
            encoding: .utf8
        )
        let shellSource = try String(
            contentsOf: root.appendingPathComponent("Sources/PingScopeiOS/PingScopeIOSShell.swift"),
            encoding: .utf8
        )
        XCTAssertTrue(appSource.contains("@Published var connectivityTipsEnabled: Bool"))
        XCTAssertTrue(appSource.contains("UserDefaults.standard.pingScopeIOSConnectivityTipsEnabled = connectivityTipsEnabled"))
        XCTAssertTrue(appSource.contains("self.connectivityTipsEnabled = UserDefaults.standard.pingScopeIOSConnectivityTipsEnabled"))
        XCTAssertTrue(appSource.contains("connectivityTipsEnabled: model.connectivityTipsEnabled"))
        XCTAssertTrue(appSource.contains("onSetConnectivityTipsEnabled: { isEnabled in\n                    model.connectivityTipsEnabled = isEnabled"))

        XCTAssertTrue(shellSource.contains("var pingScopeIOSConnectivityTipsEnabled: Bool"))
        XCTAssertTrue(shellSource.contains("Toggle(\"Connectivity Tips\", isOn: Binding("))
        XCTAssertTrue(shellSource.contains("set: { onSetConnectivityTipsEnabled($0) }"))
        XCTAssertTrue(shellSource.contains("connectivityTipsEnabled: connectivityTipsEnabled"))
    }

    func testIOSLiveActivityPreferencesShipHonestSettingsAndLifecycleWiring() throws {
        let root = try repositoryRoot()
        let appSource = try String(
            contentsOf: root.appendingPathComponent("Sources/PingScopeiOSApp/PingScopeIOSApp.swift"),
            encoding: .utf8
        )
        let shellSource = try String(
            contentsOf: root.appendingPathComponent("Sources/PingScopeiOS/PingScopeIOSShell.swift"),
            encoding: .utf8
        )
        let extensionSource = try String(
            contentsOf: root.appendingPathComponent("PingScopeLiveActivity/PingScopeLiveActivityBundle.swift"),
            encoding: .utf8
        )

        XCTAssertTrue(appSource.contains("liveActivityOwnershipCoordinator.setMasterEnabled(isEnabled)"))
        XCTAssertTrue(appSource.contains("liveActivityOwnershipCoordinator.pauseOwnedIfAllowed"))
        XCTAssertTrue(appSource.contains("showsDynamicIslandDetails: liveActivityPreferences.dynamicIslandDetailsEnabled"))
        XCTAssertTrue(shellSource.contains("Section(\"Live Activity\")"))
        XCTAssertTrue(shellSource.contains("Toggle(\"Lock Screen Live Activity\""))
        XCTAssertTrue(shellSource.contains("Toggle(\"Dynamic Island Details\""))
        XCTAssertTrue(shellSource.contains(".disabled(!lockScreenLiveActivityEnabled)"))
        XCTAssertTrue(shellSource.contains("controls the Live Activity on both the Lock Screen and Dynamic Island"))
        XCTAssertTrue(shellSource.contains("cannot remove the system surface independently"))
        XCTAssertTrue(extensionSource.contains("dynamicIslandRegionDecisions(contentState: context.state).expanded"))
        XCTAssertTrue(extensionSource.contains("dynamicIslandRegionDecisions(contentState: context.state).compactLeading"))
        XCTAssertTrue(extensionSource.contains("dynamicIslandRegionDecisions(contentState: context.state).compactTrailing"))
        XCTAssertTrue(extensionSource.contains("dynamicIslandRegionDecisions(contentState: context.state).minimal"))
        XCTAssertTrue(extensionSource.contains("case .statusOnly:"))
        XCTAssertTrue(extensionSource.contains("identityColor(for: row.identityColor)"))
    }

    func testIOSPathHandlerPublishesStatusChangesWithoutWaitingForDebouncedGatewayDetection() throws {
        let source = try String(
            contentsOf: try repositoryRoot().appendingPathComponent("Sources/PingScopeiOSApp/PingScopeIOSApp.swift"),
            encoding: .utf8
        )
        XCTAssertEqual(source.components(separatedBy: "pathMonitor.pathUpdateHandler =").count - 1, 1)

        let handlerStart = try XCTUnwrap(source.range(of: "pathMonitor.pathUpdateHandler ="))
        let handlerEnd = try XCTUnwrap(
            source.range(of: "pathMonitor.start(queue:", range: handlerStart.upperBound..<source.endIndex)
        )
        let handler = source[handlerStart.lowerBound..<handlerEnd.lowerBound]
        // Offline transitions have to reach widgets even if there is no gateway to detect.
        let status = try XCTUnwrap(handler.range(of: "let statusChanged = statusCache.record(NetworkConnectivityStatus(path: path))"))
        let publishPattern = #"if statusChanged\s*\{\s*Task \{ @MainActor \[weak self\] in\s*await self\?\.publishWidgetSnapshot\(\)"#
        let publish = try XCTUnwrap(handler.range(of: publishPattern, options: .regularExpression))
        let cancel = try XCTUnwrap(handler.range(of: "self.pathDebounceTask?.cancel()"))
        let satisfiedGuard = try XCTUnwrap(handler.range(of: "guard path.status == .satisfied else { return }"))
        let debounce = try XCTUnwrap(handler.range(of: "self.pathDebounceTask = Task"))
        let refreshPattern = #"guard model\.pathUpdateGeneration == generation else \{ return \}\s*_ = await model\.refreshDefaultGatewayHost\(\s*shouldCreateIfMissing: false,\s*shouldSelect: false,\s*statusVerb: "updated",\s*context: context\s*\)"#
        let refresh = try XCTUnwrap(handler.range(of: refreshPattern, options: .regularExpression))
        XCTAssertLessThan(status.lowerBound, publish.lowerBound)
        XCTAssertLessThan(publish.lowerBound, cancel.lowerBound)
        XCTAssertLessThan(cancel.lowerBound, satisfiedGuard.lowerBound)
        XCTAssertLessThan(satisfiedGuard.lowerBound, debounce.lowerBound)
        XCTAssertLessThan(debounce.lowerBound, refresh.lowerBound)

        let decisionStart = try XCTUnwrap(source.range(of: "private func refreshDefaultGatewayHost("))
        let decisionEnd = try XCTUnwrap(
            source.range(of: "private var defaultGatewayHostIndex:", range: decisionStart.upperBound..<source.endIndex)
        )
        let decisionRoute = source[decisionStart.lowerBound..<decisionEnd.lowerBound]
        let decisionPattern = #"sessionModel\.gatewayHostUpdate\(\s*hosts: hosts,\s*selectedHostID: snapshot\.host\.id,\s*detectedHost: normalizedDetectedHost,\s*shouldCreateIfMissing: shouldCreateIfMissing,\s*shouldSelect: shouldSelect\s*\)"#
        XCTAssertNotNil(decisionRoute.range(of: decisionPattern, options: .regularExpression))
        XCTAssertFalse(decisionRoute.contains("detectedHost.address != lastGatewayAddress"))
    }

    func testAllHostsGatewaySelectionUpdatesRememberedFocusBeforePersistence() throws {
        let source = try String(
            contentsOf: try repositoryRoot().appendingPathComponent("Sources/PingScopeiOSApp/PingScopeIOSApp.swift"),
            encoding: .utf8
        )
        let decisionStart = try XCTUnwrap(source.range(of: "private func refreshDefaultGatewayHost("))
        let decisionEnd = try XCTUnwrap(
            source.range(of: "private var defaultGatewayHostIndex:", range: decisionStart.upperBound..<source.endIndex)
        )
        let decisionRoute = source[decisionStart.lowerBound..<decisionEnd.lowerBound]

        XCTAssertEqual(
            decisionRoute.components(separatedBy: "applyAllHostsGatewaySelection(update)").count - 1,
            2,
            "Both created and existing All Hosts branches must update remembered focus before saving."
        )
        XCTAssertTrue(decisionRoute.contains("persistHostSelection(selectedHostID: update.selectedHostID)"))
        XCTAssertFalse(decisionRoute.contains("persistHostSelection()"))
    }

    func testAcceptedHostDeliveryReloadsLatestSharedStateOnBothApps() throws {
        let root = try repositoryRoot()
        let iosApp = try String(
            contentsOf: root.appendingPathComponent("Sources/PingScopeiOSApp/PingScopeIOSApp.swift"),
            encoding: .utf8
        )
        let macApp = try String(
            contentsOf: root.appendingPathComponent("Sources/PingScopeApp/PingScopeModel.swift"),
            encoding: .utf8
        )
        let macEndpoints = try String(
            contentsOf: root.appendingPathComponent("Sources/PingScopeApp/PingScopeModel+NetworkEndpoints.swift"),
            encoding: .utf8
        )

        XCTAssertTrue(iosApp.contains("hostStore.resolveAcceptedHostState(state)"))
        XCTAssertTrue(iosApp.contains("let generation = self.hostMutationGeneration"))
        XCTAssertTrue(iosApp.contains("isCurrentMutation:"))
        XCTAssertTrue(iosApp.contains("acceptedMutationIsCurrent:"))
        XCTAssertTrue(iosApp.contains("hostStore.commitAcceptedHostState(resolvedState)"))
        XCTAssertTrue(macApp.contains("hostConfigPersistence.resolveAcceptedHostState(state)"))
        XCTAssertTrue(macApp.contains("await hostMutationCommits.perform"))
        XCTAssertTrue(macApp.contains("runtime.reconcileAcceptedHostState("))
        XCTAssertTrue(macApp.contains("hostConfigPersistence.commitAcceptedHostState(resolvedState, primaryIsExplicit: acceptedSnapshot.primaryIsExplicit)"))
        XCTAssertEqual(
            macEndpoints.components(separatedBy: "performAutomaticHostMutation").count - 1,
            3,
            "Starlink upsert/removal and default-gateway refresh must share the host commit queue."
        )
    }

    func testIOSFocusedLaunchHydratesAndMarksPeerRowsCachedWithinBoundedHistory() throws {
        let root = try repositoryRoot()
        let source = try String(
            contentsOf: root.appendingPathComponent("Sources/PingScopeiOSApp/PingScopeIOSApp.swift"),
            encoding: .utf8
        )

        XCTAssertTrue(source.contains("await refreshFocusedPeerPresentation()"))
        XCTAssertTrue(source.contains("Date().addingTimeInterval(-24 * 60 * 60)"))
        let refreshStart = try XCTUnwrap(source.range(of: "private func refreshFocusedPeerPresentation() async"))
        let nextFunctionStart = try XCTUnwrap(
            source.range(of: "private func refreshRangedHistory(", range: refreshStart.upperBound..<source.endIndex)
        )
        let focusedRefresh = source[refreshStart.lowerBound..<nextFunctionStart.lowerBound]
        XCTAssertTrue(focusedRefresh.contains("applyFocusedPeerPresentation(PingScopeIOSFocusedPeerPresentation("))
        XCTAssertTrue(focusedRefresh.contains("selectedHostID: requestedHostID"))
        XCTAssertFalse(focusedRefresh.contains("health.ingest(sample)"))
    }

    func testIOSFocusedHostSwitchNeutralizesRowsBeforePublishingIdentityAndNilStoreRebuilds() throws {
        let source = try String(
            contentsOf: try repositoryRoot().appendingPathComponent("Sources/PingScopeiOSApp/PingScopeIOSApp.swift"),
            encoding: .utf8
        )
        let switchStart = try XCTUnwrap(source.range(of: "private func switchToHostAsync("))
        let allHostsSwitchStart = try XCTUnwrap(
            source.range(of: "private func switchToAllHostsAsync(", range: switchStart.upperBound..<source.endIndex)
        )
        let focusedSwitch = source[switchStart.lowerBound..<allHostsSwitchStart.lowerBound]
        let transition = try XCTUnwrap(focusedSwitch.range(of: "PingScopeIOSFocusedPeerPresentation.transitioning("))
        let scopePublish = try XCTUnwrap(focusedSwitch.range(of: "self.hostScope = .focused"))
        let identityPublish = try XCTUnwrap(focusedSwitch.range(of: "self.snapshot = LiveMonitorSessionSnapshot("))

        XCTAssertTrue(focusedSwitch.contains("outgoingHostID: self.snapshot.host.id"))
        XCTAssertTrue(focusedSwitch.contains("outgoingSamples: self.snapshot.series.samples"))
        XCTAssertLessThan(transition.lowerBound, scopePublish.lowerBound)
        XCTAssertLessThan(transition.lowerBound, identityPublish.lowerBound)

        let historyStart = try XCTUnwrap(source.range(of: "private func refreshHistory(force:"))
        let peerRefreshStart = try XCTUnwrap(
            source.range(of: "private func refreshFocusedPeerPresentation()", range: historyStart.upperBound..<source.endIndex)
        )
        let refreshHistory = source[historyStart.lowerBound..<peerRefreshStart.lowerBound]
        let nilStore = try XCTUnwrap(refreshHistory.range(of: "guard let historyStore else"))
        let cutoff = try XCTUnwrap(refreshHistory.range(of: "let cutoff =", range: nilStore.upperBound..<refreshHistory.endIndex))
        let nilStoreBranch = refreshHistory[nilStore.lowerBound..<cutoff.lowerBound]

        XCTAssertTrue(nilStoreBranch.contains("applyFocusedPeerPresentation("))
        XCTAssertTrue(nilStoreBranch.contains("PingScopeIOSFocusedPeerPresentation("))
    }

    func testIOSOtherHostsAndHostsTabRenderAccessibleCachedLatencyAndMiniGraphs() throws {
        let source = try String(
            contentsOf: try repositoryRoot().appendingPathComponent("Sources/PingScopeiOS/PingScopeIOSShell.swift"),
            encoding: .utf8
        )
        let otherHostsStart = try XCTUnwrap(source.range(of: "private func otherHostsCard("))
        let monitorRowsStart = try XCTUnwrap(
            source.range(of: "private func monitorHostRows(", range: otherHostsStart.upperBound..<source.endIndex)
        )
        let hostsTabStart = try XCTUnwrap(source.range(of: "private var hostsTab: some View"))
        let historyTabStart = try XCTUnwrap(
            source.range(of: "private var historyTab: some View", range: hostsTabStart.upperBound..<source.endIndex)
        )
        let rowStart = try XCTUnwrap(source.range(of: "private func allHostsRow("))
        let sectionHeaderStart = try XCTUnwrap(
            source.range(of: "private func sectionHeader(", range: rowStart.upperBound..<source.endIndex)
        )
        let otherHosts = source[otherHostsStart.lowerBound..<monitorRowsStart.lowerBound]
        let hostsTab = source[hostsTabStart.lowerBound..<historyTabStart.lowerBound]
        let shippingRow = source[rowStart.lowerBound..<sectionHeaderStart.lowerBound]

        XCTAssertTrue(otherHosts.contains("cachedRows[host.id]"))
        XCTAssertTrue(otherHosts.contains("allHostsRow("))
        XCTAssertTrue(otherHosts.contains("action: .focus"))
        XCTAssertTrue(hostsTab.contains("HostsTabRow("))
        XCTAssertTrue(hostsTab.contains("allHostsRow("))
        XCTAssertTrue(hostsTab.contains("action: .edit"))
        XCTAssertTrue(shippingRow.contains("PingScopeIOSSparkline(renderData: graphData"))
        XCTAssertTrue(shippingRow.contains("Text(presentation.latencyText)"))
        XCTAssertTrue(shippingRow.contains("if let cacheLabel = presentation.cacheLabel"))
        XCTAssertTrue(shippingRow.contains("Text(cacheLabel)"))
        XCTAssertTrue(shippingRow.contains(".accessibilityLabel(presentation.accessibilityLabel)"))
    }

    func testIOSHostSwitcherUsesStandardTelemetryRowsInSavedOrder() throws {
        let source = try String(
            contentsOf: try repositoryRoot().appendingPathComponent("Sources/PingScopeiOS/PingScopeIOSShell.swift"),
            encoding: .utf8
        )
        let switcherStart = try XCTUnwrap(source.range(of: "private var hostSwitcher: some View"))
        let allHostsRowStart = try XCTUnwrap(
            source.range(of: "private func allHostsSwitcherRow(", range: switcherStart.upperBound..<source.endIndex)
        )
        let switcher = source[switcherStart.lowerBound..<allHostsRowStart.lowerBound]

        XCTAssertTrue(switcher.contains("PingScopeIOSSwitchHostPresentation("))
        XCTAssertTrue(switcher.contains("ForEach(switcherPresentation.items)"))
        XCTAssertTrue(switcher.contains("let allHostsGraphPresentation = allHostsGraphPresentationMemo.resolve"))
        XCTAssertTrue(switcher.contains("allHostsRow("))
        XCTAssertTrue(switcher.contains("allHostsGraphPresentation: switcherPresentation.allHostsGraphPresentation"))
        XCTAssertTrue(switcher.contains("isSelected: concreteItem.isSelected"))
        XCTAssertFalse(switcher.contains("showsSparkline: false"))
    }

    func testIOSMonitorSettingsOmitsSessionStatusButKeepsRunControl() throws {
        let source = try String(
            contentsOf: try repositoryRoot().appendingPathComponent("Sources/PingScopeiOS/PingScopeIOSShell.swift"),
            encoding: .utf8
        )
        let settingsStart = try XCTUnwrap(source.range(of: "private var monitorSettings: some View"))
        let tabBarStart = try XCTUnwrap(
            source.range(of: "private var floatingTabBar: some View", range: settingsStart.upperBound..<source.endIndex)
        )
        let settings = source[settingsStart.lowerBound..<tabBarStart.lowerBound]

        XCTAssertFalse(settings.contains("Section(\"Session\")"))
        XCTAssertFalse(source.contains("private var remainingText: String"))
        XCTAssertTrue(source.contains("private var runControl: some View"))
        XCTAssertTrue(source.contains("runControlSegment(label: Text(\"Live\"), duration: .continuous, selectedDuration: selectedDuration)"))
    }

    func testAppStoreSchemeDoesNotBuildDeveloperIDApp() throws {
        let root = try repositoryRoot()
        let scheme = try String(contentsOf: root.appendingPathComponent("PingScope.xcodeproj/xcshareddata/xcschemes/PingScope-AppStore.xcscheme"), encoding: .utf8)
        XCTAssertFalse(scheme.contains("BlueprintName = \"PingScopeApp\""), "App Store scheme should not build the Developer ID app target")
        let project = try String(contentsOf: root.appendingPathComponent("PingScope.xcodeproj/project.pbxproj"), encoding: .utf8)
        let document = try XMLDocument(xmlString: scheme, options: [])
        let enabledReferences = try document.nodes(
            forXPath: "/Scheme/TestAction/Testables/TestableReference[@skipped='NO']/BuildableReference"
        )
        let enabledTargets = try enabledReferences.map { reference in
            try XCTUnwrap((reference as? XMLElement)?.attribute(forName: "BlueprintName")?.stringValue)
        }
        let hostlessTargets: Set<String> = [
            "PingScopeCoreTests", "PingScopeHistoryKitTests", "PingScopeCloudSyncTests",
            "PingScopeiOSTests", "PingScopeExtensionSupportTests", "PingScopeBuildGraphTests",
        ]
        XCTAssertEqual(Set(enabledTargets), hostlessTargets, "Keep all six hostless targets without adding a test host from another flavor")
        for name in enabledTargets {
            let testTarget = try targetBlock(named: name, in: project)
            XCTAssertFalse(
                try target(testTarget, dependsOn: "PingScopeApp", in: project),
                "Enabled test target \(name) pulls the Developer ID app into App Store testing"
            )
        }
    }

    func testSwiftPMUsesModuleAlignedTestTargets() throws {
        let manifest = try String(
            contentsOf: try repositoryRoot().appendingPathComponent("Package.swift"),
            encoding: .utf8
        )
        let expectedTargets: [(String, [String], String)] = [
            ("PingScopeCoreTests", ["PingScopeCore"], "Tests/PingScopeFreshTests/Core"),
            ("PingScopeHistoryKitTests", ["PingScopeCore", "PingScopeHistoryKit"], "Tests/PingScopeFreshTests/History"),
            ("PingScopeCloudSyncTests", ["PingScopeCore", "PingScopeCloudSync", "PingScopeObjCExceptionBoundary"], "Tests/PingScopeFreshTests/Cloud"),
            ("PingScopeiOSTests", ["PingScopeCore", "PingScopeHistoryKit", "PingScopeiOS"], "Tests/PingScopeFreshTests/iOS"),
            ("PingScopeMacAppTests", ["PingScopeCore", "PingScopeHistoryKit", "PingScope"], "Tests/PingScopeFreshTests/MacApp"),
            ("PingScopeExtensionSupportTests", ["PingScopeCore", "PingScopeExtensionSupport"], "Tests/PingScopeFreshTests/ExtensionSupport"),
            ("PingScopeBuildGraphTests", [], "Tests/PingScopeFreshTests/BuildGraph")
        ]

        XCTAssertEqual(expectedTargets.count, 7, "Every module-aligned test target must be guarded")

        for (name, dependencies, path) in expectedTargets {
            XCTAssertTrue(manifest.contains("name: \"\(name)\""), "Missing \(name)")
            let dependencyList = dependencies.map { "\"\($0)\"" }.joined(separator: ", ")
            XCTAssertTrue(
                manifest.contains("dependencies: [\(dependencyList)]"),
                "\(name) should declare only [\(dependencyList)]"
            )
            XCTAssertTrue(manifest.contains("path: \"\(path)\""), "\(name) should retain its isolated path")
        }
        XCTAssertFalse(manifest.contains("name: \"PingScopeTests\""), "Monolithic test target remains")
    }

    func testSwiftPMTargetPathsCompileEveryPackageSourceExactlyOnce() throws {
        let root = try repositoryRoot()
        let manifest = try String(contentsOf: root.appendingPathComponent("Package.swift"), encoding: .utf8)
        let targetPaths = [
            "Sources/PingScopeExtensionSupport",
            "Sources/PingScopeCore",
            "Sources/PingScopeCloudSync",
            "Sources/PingScopeHistoryKit",
            "Sources/PingScopeLiveActivitySupport",
            "Sources/PingScopeiOS",
            "Sources/PingScopeApp",
            "Sources/PingScopeExportValidate",
            "Sources/PingScopeProbeValidate",
        ]

        XCTAssertFalse(manifest.contains("exclude:"), "Implicit target membership should not omit source files")
        XCTAssertFalse(manifest.contains("sources:"), "Implicit target membership should compile each target path recursively")
        for path in targetPaths {
            XCTAssertEqual(manifest.components(separatedBy: "path: \"\(path)\"").count - 1, 1, path)
        }

        let packageSources = try targetPaths.flatMap { path in
            try swiftSources(beneath: root.appendingPathComponent(path), relativeTo: root)
        }
        let allPackageEligibleSources = try swiftSources(
            beneath: root.appendingPathComponent("Sources"),
            relativeTo: root
        ).filter { !$0.hasPrefix("Sources/PingScopeiOSApp/") }

        XCTAssertEqual(packageSources.count, Set(packageSources).count, "A source is covered by more than one target path")
        XCTAssertEqual(Set(packageSources), Set(allPackageEligibleSources), "A SwiftPM source is orphaned or assigned outside its target path")
    }

    func testExtensionTargetsUseMinimalPackageProductsAndFrameworkPhases() throws {
        let project = try String(
            contentsOf: try repositoryRoot().appendingPathComponent("PingScope.xcodeproj/project.pbxproj"),
            encoding: .utf8
        )
        let widgetTarget = try targetBlock(named: "widgetExtension", in: project)
        let widgetFrameworks = try buildPhase(named: "Frameworks", for: widgetTarget, in: project)
        XCTAssertTrue(try targetDeclaresPackageProduct("PingScopeExtensionSupport", target: widgetTarget, in: project))
        XCTAssertTrue(try frameworkPhase(widgetFrameworks, linksPackageProduct: "PingScopeExtensionSupport", in: project))

        let liveActivityTarget = try targetBlock(named: "PingScopeLiveActivityExtension", in: project)
        let liveActivityFrameworks = try buildPhase(named: "Frameworks", for: liveActivityTarget, in: project)
        XCTAssertTrue(try targetDeclaresPackageProduct("PingScopeLiveActivitySupport", target: liveActivityTarget, in: project))
        XCTAssertTrue(try frameworkPhase(liveActivityFrameworks, linksPackageProduct: "PingScopeLiveActivitySupport", in: project))

        for productName in ["PingScopeCore", "PingScopeiOS", "PingScopeHistoryKit", "PingScopeCloudSync"] {
            XCTAssertFalse(try targetDeclaresPackageProduct(productName, target: widgetTarget, in: project), "Widget target links monolithic product \(productName)")
            XCTAssertFalse(try frameworkPhase(widgetFrameworks, linksPackageProduct: productName, in: project), "Widget framework phase links monolithic product \(productName)")
            XCTAssertFalse(try targetDeclaresPackageProduct(productName, target: liveActivityTarget, in: project), "Live Activity target links monolithic product \(productName)")
            XCTAssertFalse(try frameworkPhase(liveActivityFrameworks, linksPackageProduct: productName, in: project), "Live Activity framework phase links monolithic product \(productName)")
        }

        XCTAssertTrue(try packageProductBlock(named: "PingScopeExtensionSupport", in: project).contents.contains("isa = XCSwiftPackageProductDependency;"))
        XCTAssertTrue(try packageProductBlock(named: "PingScopeLiveActivitySupport", in: project).contents.contains("isa = XCSwiftPackageProductDependency;"))
        XCTAssertTrue(project.contains("path = PingScopeWidget;"), "Widget synchronized source group is missing")
        XCTAssertTrue(project.contains("path = PingScopeLiveActivity;"), "Live Activity synchronized source group is missing")
    }

    func testIOSAppBuildsAndEmbedsBothExtensionTargets() throws {
        let project = try String(
            contentsOf: try repositoryRoot().appendingPathComponent("PingScope.xcodeproj/project.pbxproj"),
            encoding: .utf8
        )
        let iosAppTarget = try targetBlock(named: "PingScopeiOSApp", in: project)
        let embedPhase = try buildPhase(named: "Embed App Extensions", for: iosAppTarget, in: project)

        XCTAssertTrue(try target(iosAppTarget, dependsOn: "PingScopeLiveActivityExtension", in: project), "iOS app must depend on Live Activity")
        XCTAssertTrue(try target(iosAppTarget, dependsOn: "widgetExtension", in: project), "iOS app must depend on Widget")
        XCTAssertTrue(embedPhase.contents.contains("PingScopeLiveActivityExtension.appex in Embed App Extensions"))
        XCTAssertTrue(embedPhase.contents.contains("widgetExtension.appex in Embed App Extensions"))
    }

    func testMacSchemesUseFlavorMatchedTestHosts() throws {
        let root = try repositoryRoot()
        let appStoreScheme = try String(
            contentsOf: root.appendingPathComponent("PingScope.xcodeproj/xcshareddata/xcschemes/PingScope-AppStore.xcscheme"),
            encoding: .utf8
        )
        let developerScheme = try String(
            contentsOf: root.appendingPathComponent("PingScope.xcodeproj/xcshareddata/xcschemes/PingScope-DeveloperID.xcscheme"),
            encoding: .utf8
        )
        let project = try String(
            contentsOf: root.appendingPathComponent("PingScope.xcodeproj/project.pbxproj"),
            encoding: .utf8
        )

        XCTAssertFalse(appStoreScheme.contains("BlueprintName = \"PingScopeTests\""))
        XCTAssertFalse(appStoreScheme.contains("BlueprintName = \"PingScopeUITests\""))
        XCTAssertTrue(developerScheme.contains("BlueprintName = \"PingScopeMacAppTests\""))
        XCTAssertTrue(
            developerScheme.contains("buildImplicitDependencies = \"NO\""),
            "The Developer ID test graph must use its explicit PingScopeApp dependency instead of discovering both mac app flavors"
        )
        XCTAssertTrue(project.contains("TEST_TARGET_NAME = PingScopeApp;"))
    }

    func testDeveloperIDReleaseValidatesAndEmbedsProvisioningProfileBeforeSigning() throws {
        let root = try repositoryRoot()
        let releaseScript = try String(
            contentsOf: root.appendingPathComponent("scripts/release-github.sh"),
            encoding: .utf8
        )
        let signingScript = try String(
            contentsOf: root.appendingPathComponent("deploy/sign-notarize.sh"),
            encoding: .utf8
        )
        let profileLibraryURL = root.appendingPathComponent("scripts/lib/developer-id-profile.sh")
        let profileLibrary = try String(contentsOf: profileLibraryURL, encoding: .utf8)

        XCTAssertTrue(releaseScript.contains("--provisioning-profile"))
        XCTAssertTrue(releaseScript.contains("--widget-provisioning-profile"))
        XCTAssertTrue(signingScript.contains("--provisioning-profile"))
        XCTAssertTrue(signingScript.contains("--widget-provisioning-profile"))
        XCTAssertTrue(signingScript.contains("validate_developer_id_profile"))
        XCTAssertTrue(signingScript.contains("embed_developer_id_profile"))
        XCTAssertTrue(signingScript.contains("PingScope.app/Contents/PlugIns/widgetExtension.appex"))
        XCTAssertLessThan(
            try XCTUnwrap(signingScript.range(of: "embed_developer_id_profile")?.lowerBound),
            try XCTUnwrap(signingScript.range(of: "codesign_sign_macos_bundle_contents")?.lowerBound),
            "the profile must be embedded before the app signature is created"
        )
        XCTAssertTrue(profileLibrary.contains("com.hadm.PingScope"))
        XCTAssertTrue(profileLibrary.contains("ProvisionsAllDevices"))
        XCTAssertTrue(profileLibrary.contains("ExpirationDate"))
    }

    func testDeveloperIDProfileValidatorAcceptsMacOSIdentifiersAndWildcardCloudKitService() throws {
        let result = try runDeveloperIDProfileValidation(
            entitlements: [
                "com.apple.application-identifier": "6R7S5GA944.com.hadm.PingScope",
                "com.apple.developer.icloud-container-identifiers": ["iCloud.com.hadm.PingScope"],
                "com.apple.developer.icloud-services": "*",
            ],
            embeddedCertificate: Data("test-certificate".utf8),
            identityFingerprint: "968B0DEF46BC735A13350F430A46F9FDA546FE01"
        )

        XCTAssertEqual(result.status, 0, result.output)
    }

    func testDeveloperIDProfileValidatorRejectsCertificateThatDoesNotMatchSigningIdentity() throws {
        let result = try runDeveloperIDProfileValidation(
            entitlements: [
                "application-identifier": "6R7S5GA944.com.hadm.PingScope",
                "com.apple.developer.icloud-container-identifiers": ["iCloud.com.hadm.PingScope"],
                "com.apple.developer.icloud-services": ["CloudKit"],
            ],
            embeddedCertificate: Data("different-certificate".utf8),
            identityFingerprint: "968B0DEF46BC735A13350F430A46F9FDA546FE01"
        )

        XCTAssertNotEqual(result.status, 0, result.output)
        XCTAssertTrue(result.output.contains("does not authorize signing identity"), result.output)
    }

    func testDeveloperIDReleaseEntryPointsRequireWidgetProfileBeforeReleaseWork() throws {
        let temporaryRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("pingscope-widget-profile-gate-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: temporaryRoot) }
        try FileManager.default.createDirectory(at: temporaryRoot, withIntermediateDirectories: true)
        let mainProfile = temporaryRoot.appendingPathComponent("main.provisionprofile")
        try Data("main-profile-placeholder".utf8).write(to: mainProfile)
        let app = temporaryRoot.appendingPathComponent("PingScope.app", isDirectory: true)
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        let root = try repositoryRoot()

        let releaseResult = try runShellCommand(
            executable: root.appendingPathComponent("scripts/release-github.sh"),
            arguments: [
                "--version", "0.5.0",
                "--dry-run",
                "--provisioning-profile", mainProfile.path,
            ]
        )
        XCTAssertNotEqual(releaseResult.status, 0, releaseResult.output)
        XCTAssertTrue(releaseResult.output.contains("widget Developer ID provisioning profile is required"), releaseResult.output)

        let signingResult = try runShellCommand(
            executable: root.appendingPathComponent("deploy/sign-notarize.sh"),
            arguments: [
                "--version", "0.5.0",
                "--app", app.path,
                "--sign-app", "Developer ID Application: Test (6R7S5GA944)",
                "--provisioning-profile", mainProfile.path,
            ]
        )
        XCTAssertNotEqual(signingResult.status, 0, signingResult.output)
        XCTAssertTrue(signingResult.output.contains("widget Developer ID provisioning profile is required"), signingResult.output)
    }

    func testDeveloperIDProfileValidatorRejectsSignedEntitlementOutsideProfileAuthorization() throws {
        let temporaryRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("pingscope-unauthorized-entitlement-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: temporaryRoot) }
        try FileManager.default.createDirectory(at: temporaryRoot, withIntermediateDirectories: true)
        let signedEntitlementsURL = temporaryRoot.appendingPathComponent("signed-entitlements.plist")
        let signedEntitlementsData = try PropertyListSerialization.data(
            fromPropertyList: ["com.apple.developer.networking.wifi-info": true],
            format: .xml,
            options: 0
        )
        try signedEntitlementsData.write(to: signedEntitlementsURL)
        let result = try runDeveloperIDProfileValidation(
            entitlements: [
                "com.apple.application-identifier": "6R7S5GA944.com.hadm.PingScope",
                "com.apple.developer.icloud-container-identifiers": ["iCloud.com.hadm.PingScope"],
                "com.apple.developer.icloud-services": "*",
                "com.apple.security.application-groups": ["group.com.hadm.pingscope", "6R7S5GA944.*"],
            ],
            embeddedCertificate: Data("test-certificate".utf8),
            identityFingerprint: "968B0DEF46BC735A13350F430A46F9FDA546FE01",
            signedEntitlementsURL: signedEntitlementsURL
        )

        XCTAssertNotEqual(result.status, 0, result.output)
        XCTAssertTrue(result.output.contains("com.apple.developer.networking.wifi-info is not authorized"), result.output)
    }

    func testDeveloperIDSigningCLIEmbedsBothProfilesAndSignsNestedBundleBeforePrepareOnlyExit() throws {
        let temporaryRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("pingscope-signing-cli-\(UUID().uuidString)", isDirectory: true)
        let version = "0.0.0-test\(UUID().uuidString.replacingOccurrences(of: "-", with: ""))"
        let artifactRoot = URL(fileURLWithPath: "/private/tmp/artifacts/PingScope-v\(version)", isDirectory: true)
        defer {
            try? FileManager.default.removeItem(at: temporaryRoot)
            try? FileManager.default.removeItem(at: artifactRoot)
        }
        try FileManager.default.createDirectory(at: temporaryRoot, withIntermediateDirectories: true)

        let app = temporaryRoot.appendingPathComponent("PingScope.app", isDirectory: true)
        let widget = app.appendingPathComponent("Contents/PlugIns/widgetExtension.appex", isDirectory: true)
        try createTestBundle(
            at: app,
            identifier: "com.hadm.PingScope",
            executable: "PingScope"
        )
        try createTestBundle(
            at: widget,
            identifier: "com.hadm.PingScope.widget",
            executable: "widgetExtension"
        )

        let certificate = Data("test-certificate".utf8)
        let mainProfile = temporaryRoot.appendingPathComponent("main.provisionprofile")
        let widgetProfile = temporaryRoot.appendingPathComponent("widget.provisionprofile")
        try Data("main-profile".utf8).write(to: mainProfile)
        try Data("widget-profile".utf8).write(to: widgetProfile)
        let mainDecoded = temporaryRoot.appendingPathComponent("main-decoded.plist")
        let widgetDecoded = temporaryRoot.appendingPathComponent("widget-decoded.plist")
        try writeTestProfile(
            to: mainDecoded,
            certificate: certificate,
            entitlements: [
                "com.apple.application-identifier": "6R7S5GA944.com.hadm.PingScope",
                "com.apple.developer.team-identifier": "6R7S5GA944",
                "com.apple.developer.icloud-container-identifiers": ["iCloud.com.hadm.PingScope"],
                "com.apple.developer.icloud-services": "*",
                "com.apple.developer.aps-environment": "production",
                "com.apple.developer.icloud-container-environment": "Production",
                "com.apple.security.application-groups": ["6R7S5GA944.group.com.hadm.PingScope"],
            ]
        )
        try writeTestProfile(
            to: widgetDecoded,
            certificate: certificate,
            entitlements: [
                "com.apple.application-identifier": "6R7S5GA944.com.hadm.PingScope.widget",
                "com.apple.security.application-groups": ["6R7S5GA944.group.com.hadm.PingScope"],
            ]
        )

        let codesignLog = temporaryRoot.appendingPathComponent("codesign.log")
        let securityShim = temporaryRoot.appendingPathComponent("security")
        let securityScript = """
        #!/bin/bash
        if [[ "$1" == "cms" ]]; then
          if [[ "$4" == *widget.provisionprofile ]]; then
            cat "$PING_SCOPE_TEST_WIDGET_PROFILE"
          else
            cat "$PING_SCOPE_TEST_MAIN_PROFILE"
          fi
          exit 0
        fi
        if [[ "$1" == "find-certificate" ]]; then
          echo "SHA-1 hash: 968B0DEF46BC735A13350F430A46F9FDA546FE01"
          exit 0
        fi
        exit 64
        """
        try Data(securityScript.utf8).write(to: securityShim)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: securityShim.path)
        let codesignShim = temporaryRoot.appendingPathComponent("codesign")
        let codesignScript = """
        #!/bin/bash
        printf '%s\\n' "$*" >> "$PING_SCOPE_TEST_CODESIGN_LOG"
        exit 0
        """
        try Data(codesignScript.utf8).write(to: codesignShim)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: codesignShim.path)

        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = "\(temporaryRoot.path):/usr/bin:/bin"
        // A simultaneous validation used to reserve this literal name on macOS.
        let otherProfile = temporaryRoot.appendingPathComponent("pingscope-profile.XXXXXX.plist")
        try Data("in use".utf8).write(to: otherProfile)
        environment["TMPDIR"] = temporaryRoot.path
        environment["PING_SCOPE_TEST_MAIN_PROFILE"] = mainDecoded.path
        environment["PING_SCOPE_TEST_WIDGET_PROFILE"] = widgetDecoded.path
        environment["PING_SCOPE_TEST_CODESIGN_LOG"] = codesignLog.path
        let result = try runShellCommand(
            executable: try repositoryRoot().appendingPathComponent("deploy/sign-notarize.sh"),
            arguments: [
                "--version", version,
                "--app", app.path,
                "--sign-app", "Developer ID Application: Test (6R7S5GA944)",
                "--provisioning-profile", mainProfile.path,
                "--widget-provisioning-profile", widgetProfile.path,
                "--prepare-only",
            ],
            environment: environment
        )

        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertEqual(try String(contentsOf: otherProfile, encoding: .utf8), "in use")
        XCTAssertEqual(
            try Data(contentsOf: artifactRoot.appendingPathComponent("PingScope.app/Contents/embedded.provisionprofile")),
            try Data(contentsOf: mainProfile)
        )
        XCTAssertEqual(
            try Data(contentsOf: artifactRoot.appendingPathComponent("PingScope.app/Contents/PlugIns/widgetExtension.appex/Contents/embedded.provisionprofile")),
            try Data(contentsOf: widgetProfile)
        )
        let signingCommands = try String(contentsOf: codesignLog, encoding: .utf8)
        XCTAssertTrue(signingCommands.contains("widgetExtension.appex"), signingCommands)
        XCTAssertTrue(signingCommands.contains("--identifier com.hadm.PingScope"), signingCommands)
        XCTAssertTrue(signingCommands.contains("--verify --deep --strict"), signingCommands)
    }

    func testAppcastAcceptsBareGenerateAppcastNameFromPathAndEnvironment() throws {
        let root = try repositoryRoot()
        let temporaryRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("pingscope-appcast-path-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: temporaryRoot) }
        let binDirectory = temporaryRoot.appendingPathComponent("bin", isDirectory: true)
        let releaseDirectory = temporaryRoot.appendingPathComponent("release", isDirectory: true)
        try FileManager.default.createDirectory(at: binDirectory, withIntermediateDirectories: true)
        let dmg = temporaryRoot.appendingPathComponent("PingScope.dmg")
        try Data("dmg".utf8).write(to: dmg)
        let log = temporaryRoot.appendingPathComponent("tool.log")
        let tool = binDirectory.appendingPathComponent("generate_appcast")
        try Data("#!/bin/bash\nprintf '%s\\n' \"$*\" > \"\(log.path)\"\nexit 0\n".utf8).write(to: tool)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
        let environment = [
            "PATH": "\(binDirectory.path):/usr/bin:/bin",
            "HOME": temporaryRoot.path,
        ]

        let direct = try runShellCommand(
            executable: root.appendingPathComponent("scripts/appcast.sh"),
            arguments: [
                "--release-dir", releaseDirectory.path,
                "--dmg", dmg.path,
                "--download-url-prefix", "https://example.org/updates/",
                "--generate-appcast", "generate_appcast",
            ],
            environment: environment
        )
        XCTAssertEqual(direct.status, 0, direct.output)
        let arguments = try String(contentsOf: log, encoding: .utf8)
        XCTAssertTrue(arguments.contains("--account pingscope-ed25519-v2 "), arguments)
        XCTAssertTrue(arguments.contains("--informational-update-versions <99 "), arguments)
        XCTAssertTrue(arguments.contains("--link https://keithah.github.io/pingscope/#download "), arguments)

        try? FileManager.default.removeItem(at: log)
        var env = environment
        env["SPARKLE_GENERATE_APPCAST"] = "generate_appcast"
        env["SPARKLE_KEY_ACCOUNT"] = "test-account"
        let viaEnvironment = try runShellCommand(
            executable: root.appendingPathComponent("scripts/appcast.sh"),
            arguments: [
                "--release-dir", releaseDirectory.path,
                "--dmg", dmg.path,
                "--download-url-prefix", "https://example.org/updates/",
            ],
            environment: env
        )
        XCTAssertEqual(viaEnvironment.status, 0, viaEnvironment.output)
        XCTAssertTrue((try String(contentsOf: log, encoding: .utf8)).contains("--account test-account "))
    }

    func testLaterSparkleFeedKeepsManualUpdateOnlyForBuildsBefore99() throws {
        let root = try repositoryRoot()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("sparkle-feed-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let curl = directory.appendingPathComponent("curl")
        try Data("#!/bin/bash\ncp \"$FEED\" \"${!#}\"\n".utf8).write(to: curl)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: curl.path)
        let feed = directory.appendingPathComponent("appcast.xml")
        let plist = try Data(contentsOf: root.appendingPathComponent("Configuration/Info.plist"))
        let info = try PropertyListSerialization.propertyList(from: plist, format: nil) as? [String: Any]
        let minimum = try XCTUnwrap(info?["LSMinimumSystemVersion"] as? String)
        let link = "<link>https://keithah.github.io/pingscope/#download</link>"
        let cutoff = "<sparkle:informationalUpdate><sparkle:belowVersion>99</sparkle:belowVersion></sparkle:informationalUpdate>"
        for policy in [link + cutoff, link, cutoff, link + cutoff.replacingOccurrences(of: "99", with: "100")] {
            let xml = """
            <rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle"><channel><item>
            <title>0.5.5</title><sparkle:shortVersionString>0.5.5</sparkle:shortVersionString>
            <sparkle:version>100</sparkle:version><sparkle:minimumSystemVersion>\(minimum)</sparkle:minimumSystemVersion>
            \(policy)
            <enclosure url="https://example.org/update.dmg" length="10" sparkle:edSignature="fixture"/>
            </item></channel></rss>
            """
            try Data(xml.utf8).write(to: feed)
            let result = try runShellCommand(
                executable: root.appendingPathComponent("scripts/validate-sparkle-feed.sh"),
                arguments: ["0.5.5"],
                environment: [
                    "PATH": "\(directory.path):/usr/bin:/bin", "FEED": feed.path,
                    "PING_SCOPE_BUILD_VERSION": "100", "PING_SCOPE_DOWNLOAD_DMG": "0",
                ]
            )
            if policy == link + cutoff {
                XCTAssertEqual(result.status, 0, result.output)
            } else {
                XCTAssertNotEqual(result.status, 0, policy)
                XCTAssertTrue(result.output.contains("manual update"), result.output)
            }
        }
    }

    func testLocalSparkleGateChecksEnclosureAndLengthBeforeSigningTools() throws {
        let root = try repositoryRoot()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("local feed \(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let info = try Data(contentsOf: root.appendingPathComponent("Configuration/Info.plist"))
        let plist = try PropertyListSerialization.propertyList(from: info, format: nil) as? [String: Any]
        let minimum = try XCTUnwrap(plist?["LSMinimumSystemVersion"] as? String)
        try Data("fixture".utf8).write(to: directory.appendingPathComponent("PingScope-v0.5.5.dmg"))
        for (filename, diagnostic) in [
            ("wrong.dmg", "unexpected enclosure URL"),
            ("PingScope-v0.5.5.dmg", "DMG length mismatch"),
        ] {
            let xml = """
            <rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle"><channel><item>
            <title>0.5.5</title><sparkle:shortVersionString>0.5.5</sparkle:shortVersionString>
            <sparkle:version>100</sparkle:version><sparkle:minimumSystemVersion>\(minimum)</sparkle:minimumSystemVersion>
            <link>https://keithah.github.io/pingscope/#download</link>
            <sparkle:informationalUpdate><sparkle:belowVersion>99</sparkle:belowVersion></sparkle:informationalUpdate>
            <enclosure url="https://example.org/\(filename)" length="10" sparkle:edSignature="fixture"/>
            </item></channel></rss>
            """
            try Data(xml.utf8).write(to: directory.appendingPathComponent("appcast.xml"))
            let result = try runShellCommand(
                executable: root.appendingPathComponent("scripts/validate-sparkle-feed.sh"),
                arguments: ["0.5.5", "--local-dir", directory.path],
                environment: [
                    "PING_SCOPE_PAGES_BASE_URL": "https://example.org/",
                    "PING_SCOPE_BUILD_VERSION": "100", "PING_SCOPE_DOWNLOAD_DMG": "0",
                ]
            )
            XCTAssertNotEqual(result.status, 0)
            XCTAssertTrue(result.output.contains(diagnostic), result.output)
        }
    }

    func testPrivacyRendererRejectsUnsupportedMarkupBeforeWriting() throws {
        let root = try repositoryRoot()
        let files = FileManager.default
        let copy = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? files.removeItem(at: copy) }
        let script = copy.appendingPathComponent("scripts/sync-privacy-policy.py")
        try files.createDirectory(at: script.deletingLastPathComponent(), withIntermediateDirectories: true)
        try files.copyItem(at: root.appendingPathComponent("scripts/sync-privacy-policy.py"), to: script)
        let policy = copy.appendingPathComponent("PRIVACY.md")
        let generated = copy.appendingPathComponent("deploy/site/privacy.html")
        for text in [
            "Title\n===", "---", "A | B\n--- | ---\n1 | 2", "- item", "## Heading",
            "*strong*", "![image](https://example.com)", "[terms](terms.html)", "[[nested]](https://example.com)"
        ] {
            try ("# Privacy\n\n" + text).write(to: policy, atomically: true, encoding: .utf8)
            let result = try runShellCommand(
                executable: URL(fileURLWithPath: "/usr/bin/env"), arguments: ["python3", script.path]
            )
            XCTAssertNotEqual(result.status, 0, text)
            XCTAssertTrue(result.output.contains("Unsupported Markdown"), text)
            XCTAssertFalse(files.fileExists(atPath: generated.path), text)
            try? files.removeItem(at: generated)
        }
    }

    func testPublishedPrivacyPolicyIsGeneratedFromPrivacyMarkdown() throws {
        let root = try repositoryRoot()
        let result = try runShellCommand(
            executable: URL(fileURLWithPath: "/usr/bin/env"),
            arguments: [
                "python3",
                root.appendingPathComponent("scripts/sync-privacy-policy.py").path,
                "--check",
            ]
        )
        XCTAssertEqual(result.status, 0, result.output)
        let site = try String(
            contentsOf: root.appendingPathComponent("deploy/site/index.html"),
            encoding: .utf8
        )
        XCTAssertTrue(site.contains("href=\"privacy.html\""))
        let privacy = try String(
            contentsOf: root.appendingPathComponent("deploy/site/privacy.html"),
            encoding: .utf8
        )
        XCTAssertTrue(privacy.contains("<code>~/Library/Caches/PingScope/pingscope-debug.log</code>"))
    }

    func testReleaseChecksExistingSparkleKeyBeforeNotarization() throws {
        let root = try repositoryRoot()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("sparkle-check-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let tool = directory.appendingPathComponent("generate_keys")
        let lookup = """
        #!/bin/bash
        [[ "$*" == "--account test-account -p" ]] || exit 64
        [[ -n "$TEST_PUBLIC_KEY" ]] || exit 1
        printf '%s\\n' "$TEST_PUBLIC_KEY"
        """
        try Data(lookup.utf8).write(to: tool)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
        let plist = try Data(contentsOf: root.appendingPathComponent("Configuration/Info.plist"))
        let info = try PropertyListSerialization.propertyList(from: plist, format: nil) as? [String: Any]
        let expectedKey = try XCTUnwrap(info?["SUPublicEDKey"] as? String)
        let failedLookup = directory.appendingPathComponent("plutil")
        try Data("#!/bin/sh\nexit 1\n".utf8).write(to: failedLookup)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: failedLookup.path)
        // An intentionally incomplete notary configuration stops the success
        // case before any keychain access, builds or requests to Apple.
        for (key, path, diagnostic) in [
            ("", "/usr/bin:/bin", "Cannot read the Sparkle key"),
            ("wrong-key", "/usr/bin:/bin", "does not match SUPublicEDKey"),
            (expectedKey, "\(directory.path):/usr/bin:/bin", "Cannot read SUPublicEDKey"),
            (expectedKey, "/usr/bin:/bin", "Notary API key auth requires"),
        ] {
            let result = try runShellCommand(
                executable: root.appendingPathComponent("scripts/release-github.sh"),
                arguments: [
                    "--version", "0.5.4", "--dry-run", "--notary-key-id", "test",
                    "--provisioning-profile", tool.path, "--widget-provisioning-profile", tool.path,
                ],
                environment: [
                    "PATH": path,
                    "SPARKLE_GENERATE_KEYS": tool.path,
                    "SPARKLE_KEY_ACCOUNT": "test-account",
                    "TEST_PUBLIC_KEY": key,
                ]
            )
            XCTAssertNotEqual(result.status, 0, result.output)
            XCTAssertTrue(result.output.contains(diagnostic), result.output)
        }
    }

    func testSparkleToolDiscoveryFindsResolvedXcodeArtifactsByDefault() throws {
        let temporaryRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("pingscope-sparkle-discovery-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: temporaryRoot) }
        let tool = temporaryRoot.appendingPathComponent(
            ".build/xcode-release/SourcePackages/artifacts/sparkle/Sparkle/bin/generate_keys"
        )
        try FileManager.default.createDirectory(
            at: tool.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: tool)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)

        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.environment = ["PATH": "/usr/bin:/bin"]
        process.arguments = [
            "-c",
            "cd \"$2\"; source \"$1\"; find_sparkle_tool generate_keys",
            "pingscope-test",
            try repositoryRoot().appendingPathComponent("scripts/lib/sparkle-tools.sh").path,
            temporaryRoot.path,
        ]
        process.standardOutput = output
        process.standardError = output
        try process.run()
        process.waitUntilExit()
        let discoveredPath = String(
            decoding: output.fileHandleForReading.readDataToEndOfFile(),
            as: UTF8.self
        )

        XCTAssertEqual(process.terminationStatus, 0, discoveredPath)
        XCTAssertEqual(discoveredPath, ".build/xcode-release/SourcePackages/artifacts/sparkle/Sparkle/bin/generate_keys")
    }

    func testSoakCPUCheckCalculatesDutyCycleFromPSDurations() throws {
        let script = try repositoryRoot().appendingPathComponent("scripts/soak-cpu-check.sh").path
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = [
            "-c",
            "source \"$1\"; cpu_time_to_seconds 01:02:03; elapsed_time_to_seconds 1-02:03:04; duty_cycle_percent 3723 93784",
            "pingscope-test",
            script,
        ]
        process.standardOutput = output
        process.standardError = output
        try process.run()
        process.waitUntilExit()
        let values = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)

        XCTAssertEqual(process.terminationStatus, 0, values)
        XCTAssertEqual(values.split(separator: "\n").map(String.init), ["3723.000", "93784.000", "3.970"])
    }

    /// The single current release identity, derived from the project file.
    /// Tests must not hardcode version literals: three artifacts once
    /// enshrined 0.5.2 / 0.5.1 / 0.5.0 as simultaneously "current" while
    /// disagreeing with each other.
    private func currentReleaseVersion() throws -> (marketing: String, build: String) {
        let project = try String(
            contentsOf: try repositoryRoot().appendingPathComponent("PingScope.xcodeproj/project.pbxproj"),
            encoding: .utf8
        )
        func distinctValues(after key: String) -> Set<String> {
            // Values may sit mid-line in single-line XCBuildConfiguration
            // entries, so take the text after "KEY = " up to the next ";".
            Set(project.components(separatedBy: .newlines).compactMap { line -> String? in
                guard let keyRange = line.range(of: "\(key) = ") else { return nil }
                let rest = line[keyRange.upperBound...]
                guard let end = rest.firstIndex(of: ";") else { return nil }
                return String(rest[..<end]).trimmingCharacters(in: .whitespaces)
            })
        }
        let marketing = distinctValues(after: "MARKETING_VERSION")
        let build = distinctValues(after: "CURRENT_PROJECT_VERSION")
        XCTAssertEqual(marketing.count, 1, "MARKETING_VERSION must agree across all configurations: \(marketing)")
        XCTAssertEqual(build.count, 1, "CURRENT_PROJECT_VERSION must agree across all configurations: \(build)")
        return (try XCTUnwrap(marketing.first), try XCTUnwrap(build.first))
    }

    func testReleaseVersionIsConsistentAcrossAllBuildConfigurations() throws {
        let release = try currentReleaseVersion()
        XCTAssertFalse(release.marketing.isEmpty)
        XCTAssertFalse(release.build.isEmpty)
        let tools = try repositoryRoot().appendingPathComponent("scripts/lib/sparkle-tools.sh")
        let cutoff = try runShellCommand(
            executable: URL(fileURLWithPath: "/bin/bash"),
            arguments: ["-c", #". "$1" && printf '%s' "$SPARKLE_FIRST_BUILD_WITH_CURRENT_KEY""#, "sparkle-cutoff", tools.path],
            environment: ["PATH": "/usr/bin:/bin"]
        )
        XCTAssertEqual(cutoff.status, 0, cutoff.output)
        let firstBuild = try XCTUnwrap(Int(cutoff.output.trimmingCharacters(in: .whitespacesAndNewlines)))
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(Int(release.build)), firstBuild)
    }

    func testBatteryAwareLifecycleWiringSeedsInitialStateAndSerializesUpdates() throws {
        let root = try repositoryRoot()
        let iosApp = try String(
            contentsOf: root.appendingPathComponent("Sources/PingScopeiOSApp/PingScopeIOSApp.swift"),
            encoding: .utf8
        )
        let macApp = try String(
            contentsOf: root.appendingPathComponent("Sources/PingScopeApp/PingScopeApp.swift"),
            encoding: .utf8
        )

        XCTAssertTrue(iosApp.contains(".onChange(of: scenePhase, initial: true)"))

        let iosCadenceStart = try XCTUnwrap(iosApp.range(of: "private func applyCadenceInputs("))
        let iosCadenceEnd = try XCTUnwrap(
            iosApp.range(of: "private struct LifecycleContext", range: iosCadenceStart.upperBound..<iosApp.endIndex)
        )
        let iosCadence = iosApp[iosCadenceStart.lowerBound..<iosCadenceEnd.lowerBound]
        XCTAssertTrue(iosCadence.contains("lifecycleHarness.enqueue"))
        XCTAssertFalse(iosCadence.contains("Task {"))

        let macCadenceStart = try XCTUnwrap(macApp.range(of: "private func enqueueCadenceInputs("))
        let macCadenceEnd = try XCTUnwrap(
            macApp.range(of: "private func updatePowerMonitorUIVisibility", range: macCadenceStart.upperBound..<macApp.endIndex)
        )
        let macCadence = macApp[macCadenceStart.lowerBound..<macCadenceEnd.lowerBound]
        XCTAssertTrue(macCadence.contains("pendingCadenceInputs = inputs"))
        XCTAssertTrue(macCadence.contains("guard cadenceUpdateTask == nil"))
        XCTAssertFalse(macCadence.contains("await previous?.value"))
    }

    func testWindowedStatusPresentationRefreshesCadenceVisibility() throws {
        let source = try String(
            contentsOf: try repositoryRoot().appendingPathComponent("Sources/PingScopeApp/PingScopeApp.swift"),
            encoding: .utf8
        )
        let methodStart = try XCTUnwrap(source.range(of: "private func openWindowedStatusInterface()"))
        let methodEnd = try XCTUnwrap(
            source.range(of: "private func makeDetachedStatusWindow()", range: methodStart.upperBound..<source.endIndex)
        )
        let method = source[methodStart.lowerBound..<methodEnd.lowerBound]

        XCTAssertEqual(
            method.components(separatedBy: "updatePowerMonitorUIVisibility()").count - 1,
            2,
            "Both existing and newly-created detached windows must refresh cadence visibility."
        )
    }

    func testMacPowerSourceUsesProvidingSourceAPIWithoutDictionaryCasts() throws {
        let source = try String(
            contentsOf: try repositoryRoot().appendingPathComponent("Sources/PingScopeApp/MacPowerActivityMonitor.swift"),
            encoding: .utf8
        )

        XCTAssertTrue(source.contains("IOPSGetProvidingPowerSourceType"))
        XCTAssertFalse(source.contains("IOPSCopyPowerSourcesList"))
        XCTAssertFalse(source.contains("IOPSGetPowerSourceDescription"))
        XCTAssertTrue(source.contains("case kIOPMBatteryPowerKey: return .battery"))
        XCTAssertTrue(source.contains("default: return .unknown"))
    }

    func testUITestSchemeRunsOnlyTheXCUITestTargetAgainstTheDebugApp() throws {
        let root = try repositoryRoot()
        let scheme = try String(
            contentsOf: root.appendingPathComponent("PingScope.xcodeproj/xcshareddata/xcschemes/PingScope-UITests.xcscheme"),
            encoding: .utf8
        )
        let project = try String(
            contentsOf: root.appendingPathComponent("PingScope.xcodeproj/project.pbxproj"),
            encoding: .utf8
        )

        XCTAssertTrue(scheme.contains("BlueprintName = \"PingScopeUITests\""))
        XCTAssertEqual(scheme.components(separatedBy: "<TestableReference").count - 1, 1)
        XCTAssertTrue(scheme.contains("BlueprintName = \"PingScopeApp\""))
        XCTAssertTrue(project.contains("path = Tests/PingScopeUITests;"))
        XCTAssertTrue(project.contains("path = PingScopeUITests.xctest;"))
        XCTAssertTrue(project.contains("productType = \"com.apple.product-type.bundle.ui-testing\";"))
    }

    func testUITestingModeIsDebugOnlyAndIsolatesUserData() throws {
        let source = try String(
            contentsOf: try repositoryRoot().appendingPathComponent("Sources/PingScopeApp/UITestingEnvironment.swift"),
            encoding: .utf8
        )
        XCTAssertTrue(source.contains("#if DEBUG"))
        XCTAssertTrue(source.contains("removePersistentDomain(forName: defaultsSuiteName)"))

        // Mac app code reads and writes settings through the UI-test-aware store.
        let appSources = try FileManager.default.contentsOfDirectory(
            at: try repositoryRoot().appendingPathComponent("Sources/PingScopeApp"),
            includingPropertiesForKeys: nil
        ).filter { $0.pathExtension == "swift" && $0.lastPathComponent != "UITestingEnvironment.swift" }
        XCTAssertFalse(appSources.isEmpty)
        for file in appSources {
            let contents = try String(contentsOf: file, encoding: .utf8)
            XCTAssertFalse(
                contents.contains("UserDefaults.standard"),
                "\(file.lastPathComponent) bypasses UITestingEnvironment.defaults"
            )
        }
    }

    func testXcodeTestTargetsMirrorSwiftPackageModuleBoundaries() throws {
        let root = try repositoryRoot()
        let project = try String(
            contentsOf: root.appendingPathComponent("PingScope.xcodeproj/project.pbxproj"),
            encoding: .utf8
        )
        let targetNames = [
            "PingScopeCoreTests",
            "PingScopeHistoryKitTests",
            "PingScopeCloudSyncTests",
            "PingScopeiOSTests",
            "PingScopeMacAppTests",
            "PingScopeExtensionSupportTests",
            "PingScopeBuildGraphTests",
        ]
        let sourceDirectories = [
            "Core",
            "History",
            "Cloud",
            "iOS",
            "MacApp",
            "ExtensionSupport",
            "BuildGraph",
        ]

        for targetName in targetNames {
            XCTAssertTrue(
                project.contains("PBXNativeTarget \"\(targetName)\""),
                "Xcode must preserve the SwiftPM boundary for \(targetName)."
            )
        }
        for directory in sourceDirectories {
            XCTAssertTrue(project.contains("path = Tests/PingScopeFreshTests/\(directory);"))
        }

        for schemeName in ["PingScope.xcscheme", "PingScope-DeveloperID.xcscheme"] {
            let scheme = try String(
                contentsOf: root
                    .appendingPathComponent("PingScope.xcodeproj/xcshareddata/xcschemes")
                    .appendingPathComponent(schemeName),
                encoding: .utf8
            )
            for targetName in targetNames {
                XCTAssertTrue(scheme.contains("BlueprintName = \"\(targetName)\""))
            }
            XCTAssertEqual(
                scheme.components(separatedBy: "parallelizable = \"NO\"").count - 1,
                targetNames.count
            )
        }
    }

    func testProductSiteReleaseFallbackIsCurrentAndStampedByReleasePublisher() throws {
        let root = try repositoryRoot()
        let site = try String(
            contentsOf: root.appendingPathComponent("deploy/site/index.html"),
            encoding: .utf8
        )
        let publisher = try String(
            contentsOf: root.appendingPathComponent("scripts/release-github.sh"),
            encoding: .utf8
        )

        let release = try currentReleaseVersion()
        let renderedHTML = site.replacingOccurrences(
            of: "(?s)<!--.*?-->", with: "", options: [.regularExpression], range: nil
        )
        let anchors = try NSRegularExpression(pattern: #"(?s)<a\b[^>]*>"#)
        let href = try NSRegularExpression(pattern: #"\s+href\s*=\s*"([^"]*)""#)
        let expectedURL = "https://github.com/keithah/pingscope/releases/download/v\(release.marketing)/PingScope-v\(release.marketing).dmg"
        for controlID in ["download-button", "download-button-secondary"] {
            let id = try NSRegularExpression(
                pattern: "\\s+id\\s*=\\s*\"" + NSRegularExpression.escapedPattern(for: controlID) + "\""
            )
            let matches = anchors.matches(in: renderedHTML, range: NSRange(renderedHTML.startIndex..., in: renderedHTML))
                .compactMap { match -> String? in
                    guard let range = Range(match.range, in: renderedHTML) else { return nil }
                    let anchor = String(renderedHTML[range])
                    return id.firstMatch(in: anchor, range: NSRange(anchor.startIndex..., in: anchor)) != nil ? anchor : nil
                }
            XCTAssertEqual(matches.count, 1, "The fallback control \(controlID) must exist exactly once")
            let anchor = try XCTUnwrap(matches.first)
            let match = try XCTUnwrap(href.firstMatch(in: anchor, range: NSRange(anchor.startIndex..., in: anchor)))
            let range = try XCTUnwrap(Range(match.range(at: 1), in: anchor))
            XCTAssertEqual(String(anchor[range]), expectedURL, "The download control must use the current release fallback")
        }
        // Exercise only the stamping function on a copy. The publisher itself
        // has signing, release and deployment side effects.
        let start = try XCTUnwrap(publisher.range(of: "stamp_site_release_fallbacks() {"))
        let end = try XCTUnwrap(publisher.range(of: "\n}", range: start.upperBound..<publisher.endIndex))
        let stamp = publisher[start.lowerBound..<end.upperBound]
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let copy = directory.appendingPathComponent("index.html")
        try site.write(to: copy, atomically: true, encoding: .utf8)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.environment = ["PATH": "/usr/bin:/bin"]
        process.arguments = ["-c", "\(stamp)\nstamp_site_release_fallbacks \"$1\" 9.8.7", "test", directory.path]
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        let stamped = try String(contentsOf: copy, encoding: .utf8)
        XCTAssertEqual(stamped.components(separatedBy: "releases/download/v9.8.7/PingScope-v9.8.7.dmg").count - 1, 2)
        XCTAssertTrue(stamped.contains(#"id="release-asset">PingScope-v9.8.7.dmg"#))
        XCTAssertTrue(stamped.contains("Latest Developer ID release: v9.8.7. Download information"))
        XCTAssertTrue(publisher.contains("stamp_site_release_fallbacks \"${pages_dir}\" \"${version}\""))
    }

    private func repositoryRoot() throws -> URL {
        var candidate = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        while candidate.path != "/" {
            if FileManager.default.fileExists(atPath: candidate.appendingPathComponent("Package.swift").path) {
                return candidate
            }
            candidate.deleteLastPathComponent()
        }
        throw CocoaError(.fileNoSuchFile)
    }

    private func swiftSources(beneath directory: URL, relativeTo root: URL) throws -> [String] {
        let enumerator = try XCTUnwrap(
            FileManager.default.enumerator(
                at: directory,
                includingPropertiesForKeys: [.isRegularFileKey]
            )
        )
        return try enumerator.compactMap { element in
            guard let file = element as? URL, file.pathExtension == "swift" else { return nil }
            let values = try file.resourceValues(forKeys: [.isRegularFileKey])
            guard values.isRegularFile == true else { return nil }
            return String(file.path.dropFirst(root.path.count + 1))
        }.sorted()
    }

    func testReleaseNotesMatchCurrentReleaseAndPatchFeatures() throws {
        let root = try repositoryRoot()
        let notes = try String(
            contentsOf: root.appendingPathComponent("RELEASE_NOTES.md"),
            encoding: .utf8
        )
        let release = try currentReleaseVersion()
        let releaseHeader = try XCTUnwrap(notes.range(of: "## Release\n"))
        let releaseSection = notes[releaseHeader.upperBound...]
            .components(separatedBy: "\n## ")[0]
        let releaseLines = releaseSection.split(whereSeparator: \.isNewline)
        func values(for field: String) -> [String] {
            let prefix = "- \(field):"
            return releaseLines.filter { $0.hasPrefix(prefix) }.map {
                $0.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)
            }
        }
        XCTAssertEqual(
            values(for: "Version"), [release.marketing],
            "RELEASE_NOTES.md Version must match the project MARKETING_VERSION (\(release.marketing))"
        )
        XCTAssertEqual(
            values(for: "Build"), [release.build],
            "RELEASE_NOTES.md Build must match the project CURRENT_PROJECT_VERSION (\(release.build))"
        )
        XCTAssertEqual(notes.split(separator: "\n").first.map(String.init), "# PingScope \(release.marketing)")
        XCTAssertTrue(notes.contains("outage alert"))
        XCTAssertTrue(notes.contains("CloudKit"))
        XCTAssertTrue(notes.contains("All Hosts"))
        XCTAssertFalse(notes.contains("intentionally not part of this preparation commit"))
    }

    func testDeveloperIDCloudKitIdentityMatchesProductionContainer() throws {
        let url = try repositoryRoot().appendingPathComponent("Configuration/PingScope-DeveloperID.entitlements")
        let propertyList = try PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil)
        let entitlements = try XCTUnwrap(propertyList as? [String: Any])
        let team = try XCTUnwrap(entitlements["com.apple.developer.team-identifier"] as? String)
        XCTAssertEqual(team, "6R7S5GA944")
        XCTAssertEqual(entitlements["com.apple.application-identifier"] as? String, "\(team).com.hadm.PingScope")
        XCTAssertEqual(entitlements["com.apple.developer.icloud-container-environment"] as? String, "Production")
        XCTAssertEqual(entitlements["com.apple.developer.icloud-container-identifiers"] as? [String], ["iCloud.com.hadm.PingScope"])
        XCTAssertEqual(entitlements["com.apple.developer.icloud-services"] as? [String], ["CloudKit"])
        XCTAssertEqual(entitlements["com.apple.developer.aps-environment"] as? String, "production")
    }

    private func runDeveloperIDProfileValidation(
        entitlements: [String: Any],
        embeddedCertificate: Data,
        identityFingerprint: String,
        signedEntitlementsURL: URL? = nil
    ) throws -> (status: Int32, output: String) {
        let temporaryRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("pingscope-profile-validation-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: temporaryRoot) }
        try FileManager.default.createDirectory(at: temporaryRoot, withIntermediateDirectories: true)

        let profileURL = temporaryRoot.appendingPathComponent("profile.provisionprofile")
        try Data("profile-placeholder".utf8).write(to: profileURL)
        let decodedURL = temporaryRoot.appendingPathComponent("decoded.plist")
        let decodedProfile: [String: Any] = [
            "Name": "Behavioral Developer ID Profile",
            "ExpirationDate": Date(timeIntervalSinceNow: 86_400),
            "ProvisionsAllDevices": true,
            "DeveloperCertificates": [embeddedCertificate],
            "Entitlements": entitlements,
        ]
        let decodedData = try PropertyListSerialization.data(
            fromPropertyList: decodedProfile,
            format: .xml,
            options: 0
        )
        try decodedData.write(to: decodedURL)

        let securityURL = temporaryRoot.appendingPathComponent("security")
        let securityShim = """
        #!/bin/bash
        if [[ "$1" == "cms" ]]; then
          cat "$PING_SCOPE_TEST_DECODED_PROFILE"
          exit 0
        fi
        if [[ "$1" == "find-certificate" ]]; then
          echo "SHA-1 hash: \(identityFingerprint)"
          exit 0
        fi
        exit 64
        """
        try Data(securityShim.utf8).write(to: securityURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: securityURL.path)

        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = [
            "-c",
            "source \"$1\"; validate_developer_id_profile \"$2\" com.hadm.PingScope 'Developer ID Application: Test (6R7S5GA944)' 1 \"$3\"",
            "pingscope-test",
            try repositoryRoot().appendingPathComponent("scripts/lib/developer-id-profile.sh").path,
            profileURL.path,
            signedEntitlementsURL?.path ?? "",
        ]
        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = "\(temporaryRoot.path):/usr/bin:/bin"
        environment["PING_SCOPE_TEST_DECODED_PROFILE"] = decodedURL.path
        process.environment = environment
        process.standardOutput = output
        process.standardError = output
        try process.run()
        process.waitUntilExit()
        let message = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        return (process.terminationStatus, message)
    }

    private func createTestBundle(at bundle: URL, identifier: String, executable: String) throws {
        let contents = bundle.appendingPathComponent("Contents", isDirectory: true)
        let executableDirectory = contents.appendingPathComponent("MacOS", isDirectory: true)
        try FileManager.default.createDirectory(at: executableDirectory, withIntermediateDirectories: true)
        let infoData = try PropertyListSerialization.data(
            fromPropertyList: [
                "CFBundleIdentifier": identifier,
                "CFBundleExecutable": executable,
            ],
            format: .xml,
            options: 0
        )
        try infoData.write(to: contents.appendingPathComponent("Info.plist"))
        let executableURL = executableDirectory.appendingPathComponent(executable)
        try Data("#!/bin/bash\\nexit 0\\n".utf8).write(to: executableURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executableURL.path)
    }

    private func writeTestProfile(
        to url: URL,
        certificate: Data,
        entitlements: [String: Any]
    ) throws {
        let profile: [String: Any] = [
            "Name": "Behavioral Developer ID Profile",
            "ExpirationDate": Date(timeIntervalSinceNow: 86_400),
            "ProvisionsAllDevices": true,
            "DeveloperCertificates": [certificate],
            "Entitlements": entitlements,
        ]
        let data = try PropertyListSerialization.data(
            fromPropertyList: profile,
            format: .xml,
            options: 0
        )
        try data.write(to: url)
    }

    private func runShellCommand(
        executable: URL,
        arguments: [String],
        environment: [String: String]? = nil
    ) throws -> (status: Int32, output: String) {
        let process = Process()
        let output = Pipe()
        process.executableURL = executable
        process.arguments = arguments
        process.environment = environment
        process.standardOutput = output
        process.standardError = output
        try process.run()
        process.waitUntilExit()
        let message = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        return (process.terminationStatus, message)
    }

    private struct PBXObject {
        let identifier: String
        let contents: String
    }

    private func targetBlock(named name: String, in project: String) throws -> PBXObject {
        try object(in: project) { block in
            block.contents.contains("isa = PBXNativeTarget;") && block.contents.contains("name = \(name);")
        }
    }

    private func packageProductBlock(named name: String, in project: String) throws -> PBXObject {
        try object(in: project) { block in
            block.contents.contains("isa = XCSwiftPackageProductDependency;") && block.contents.contains("productName = \(name);")
        }
    }

    private func buildPhase(named name: String, for target: PBXObject, in project: String) throws -> PBXObject {
        let identifier = try XCTUnwrap(reference(named: name, in: target.contents))
        return try objectBlock(identifier, in: project)
    }

    private func targetDeclaresPackageProduct(_ name: String, target: PBXObject, in project: String) throws -> Bool {
        target.contents.contains(try packageProductBlock(named: name, in: project).identifier)
    }

    private func frameworkPhase(_ phase: PBXObject, linksPackageProduct name: String, in project: String) throws -> Bool {
        let product = try packageProductBlock(named: name, in: project)
        return objectBlocks(in: project).contains { buildFile in
            buildFile.contents.contains("isa = PBXBuildFile;")
                && buildFile.contents.contains("productRef = \(product.identifier)")
                && phase.contents.contains(buildFile.identifier)
        }
    }

    private func target(_ target: PBXObject, dependsOn dependencyName: String, in project: String) throws -> Bool {
        let dependencyTarget = try targetBlock(named: dependencyName, in: project)
        return objectBlocks(in: project).contains { dependency in
            dependency.contents.contains("isa = PBXTargetDependency;")
                && dependency.contents.contains("target = \(dependencyTarget.identifier)")
                && target.contents.contains(dependency.identifier)
        }
    }

    private func reference(named name: String, in block: String) -> String? {
        block.split(separator: "\n").first { $0.contains("/* \(name) */") }?
            .trimmingCharacters(in: .whitespaces)
            .split(separator: " ")
            .first
            .map(String.init)
    }

    private func object(in project: String, where matches: (PBXObject) -> Bool) throws -> PBXObject {
        try XCTUnwrap(objectBlocks(in: project).first(where: matches))
    }

    private func objectBlock(_ identifier: String, in project: String) throws -> PBXObject {
        try object(in: project) { $0.identifier == identifier }
    }

    private func objectBlocks(in project: String) -> [PBXObject] {
        var blocks: [PBXObject] = []
        let lines = project.split(separator: "\n", omittingEmptySubsequences: false)
        var index = 0
        while index < lines.count {
            let line = String(lines[index])
            let identifier = line
                .trimmingCharacters(in: .whitespaces)
                .split(separator: " ", maxSplits: 1)
                .first
                .map(String.init)
            guard let identifier,
                  line.hasPrefix("\t\t"),
                  identifier.count == 24,
                  identifier.allSatisfy(\.isHexDigit) else {
                index += 1
                continue
            }
            var contents = line
            while !contents.trimmingCharacters(in: .whitespaces).hasSuffix("};"), index + 1 < lines.count {
                index += 1
                contents += "\n\(lines[index])"
            }
            blocks.append(PBXObject(identifier: identifier, contents: contents))
            index += 1
        }
        return blocks
    }
}
