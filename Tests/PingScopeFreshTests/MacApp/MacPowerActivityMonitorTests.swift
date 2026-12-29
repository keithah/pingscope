import XCTest
@testable import PingScope
@testable import PingScopeCore

final class MacPowerActivityMonitorTests: XCTestCase {
    @MainActor
    func testDisplayWakeDoesNotClearAnIndependentScreenLock() {
        var reported: [CadenceInputs] = []
        let monitor = MacPowerActivityMonitor { reported.append($0) }
        monitor.start()

        monitor.screenDidLock()
        monitor.screenDidSleep()
        monitor.screenDidWake()

        XCTAssertEqual(reported.last?.visibility, .background)
    }

    func testDefaultScreenAsleepSeedIsAwakeWhenHeadless() {
        XCTAssertFalse(MacPowerActivityMonitor.screenAsleep(
            onlineDisplayCount: 0,
            mainDisplayID: 0,
            isMainDisplayActive: false
        ))
        XCTAssertFalse(MacPowerActivityMonitor.screenAsleep(
            onlineDisplayCount: 0,
            mainDisplayID: 1,
            isMainDisplayActive: false
        ))
        XCTAssertTrue(MacPowerActivityMonitor.screenAsleep(
            onlineDisplayCount: 1,
            mainDisplayID: 1,
            isMainDisplayActive: false
        ))
        XCTAssertFalse(MacPowerActivityMonitor.screenAsleep(
            onlineDisplayCount: 1,
            mainDisplayID: 1,
            isMainDisplayActive: true
        ))
    }

    @MainActor
    func testInitialScreenLockProviderSeedsBackgroundVisibility() {
        var reported: [CadenceInputs] = []
        var lockReads = 0
        var sleepReads = 0
        let monitor = MacPowerActivityMonitor(
            screenLockedProvider: { lockReads += 1; return true },
            screenAsleepProvider: { sleepReads += 1; return false }
        ) { reported.append($0) }
        monitor.start()
        monitor.start()

        XCTAssertEqual(lockReads, 1)
        XCTAssertEqual(sleepReads, 1)
        XCTAssertEqual(reported.first?.visibility, .background)
        monitor.stop()
    }

    @MainActor
    func testAnyVisibleSurfaceKeepsTheMonitorInTheForeground() {
        for mask in 0..<8 {
            let visible = MacPowerActivityMonitor.isUIVisible(
                overlay: mask & 1 != 0, popover: mask & 2 != 0, primaryWindow: mask & 4 != 0
            )
            XCTAssertEqual(visible, mask != 0)
            for key in [false, true] {
                let holdsFocus = MacPowerActivityMonitor.holdsFocus(primaryWindow: mask & 4 != 0, overlayIsKey: key)
                XCTAssertEqual(holdsFocus, key || mask & 4 != 0)
            }
        }
    }

    func testCadenceVisibilityTracksSettingsAndHistoryWindows() throws {
        let source = try String(
            contentsOf: repositoryRoot().appendingPathComponent("Sources/PingScopeApp/PingScopeApp.swift"),
            encoding: .utf8
        )
        let settingsStart = try XCTUnwrap(source.range(of: "func openSettings()"))
        let historyStart = try XCTUnwrap(source.range(of: "func openHistory()"))
        let showOverlayStart = try XCTUnwrap(source.range(of: "func showOverlay()"))
        let settings = source[settingsStart.lowerBound..<historyStart.lowerBound]
        let history = source[historyStart.lowerBound..<showOverlayStart.lowerBound]
        // The window checks live in `hasVisiblePrimaryWindow`, which sits
        // directly above `updatePowerMonitorUIVisibility()`.
        let updateStart = try XCTUnwrap(source.range(of: "private var hasVisiblePrimaryWindow: Bool"))
        let updateEnd = try XCTUnwrap(
            source.range(
                of: "private func showContextMenu(",
                range: updateStart.upperBound..<source.endIndex
            )
        )
        let update = source[updateStart.lowerBound..<updateEnd.lowerBound]

        XCTAssertTrue(settings.contains("window.delegate = self"))
        XCTAssertTrue(history.contains("window.delegate = self"))
        XCTAssertTrue(settings.contains("updatePowerMonitorUIVisibility()"))
        XCTAssertTrue(history.contains("updatePowerMonitorUIVisibility()"))
        XCTAssertTrue(update.contains("primaryWindow: hasVisiblePrimaryWindow"))
        XCTAssertTrue(update.contains("overlayController?.window?.isKeyWindow == true"))
        let primaryEnd = try XCTUnwrap(update.range(of: "private var hasFocusHoldingWindow: Bool"))
        XCTAssertFalse(update[..<primaryEnd.lowerBound].contains("overlayController"))
        XCTAssertTrue(update.contains("settingsWindowController?.window?.isVisible == true"))
        XCTAssertTrue(update.contains("historyWindowController?.window?.isVisible == true"))
    }

    func testPowerMonitorOwnsAndTearsDownItsCallbackLifecycle() throws {
        let source = try String(
            contentsOf: repositoryRoot().appendingPathComponent("Sources/PingScopeApp/MacPowerActivityMonitor.swift"),
            encoding: .utf8
        )

        XCTAssertTrue(source.contains("private var hasStarted = false"))
        XCTAssertTrue(source.contains("guard !hasStarted else { return }"))
        XCTAssertTrue(source.contains("func stop()"))
        XCTAssertTrue(source.contains("CFRunLoopRemoveSource"))
        XCTAssertTrue(source.contains("CFRunLoopSourceInvalidate"))
        XCTAssertTrue(source.contains("deinit {\n        MainActor.assumeIsolated {\n            stop()"))
        let appSource = try String(
            contentsOf: repositoryRoot().appendingPathComponent("Sources/PingScopeApp/PingScopeApp.swift"),
            encoding: .utf8
        )
        XCTAssertTrue(appSource.contains("func applicationWillTerminate(_ notification: Notification) {\n        powerMonitor?.stop()"))
    }
}

private func repositoryRoot() -> URL {
    URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
}
