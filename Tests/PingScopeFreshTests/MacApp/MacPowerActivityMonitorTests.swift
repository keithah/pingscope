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
        var reported: CadenceInputs?
        let monitor = MacPowerActivityMonitor(
            screenLockedProvider: { false }, screenAsleepProvider: { false }
        ) { reported = $0 }
        for mask in 0..<32 {
            for overlayIsKey in [false, true] where !overlayIsKey || mask & 16 != 0 {
                let state = MacPowerActivityMonitor.WindowState(
                    detachedVisible: mask & 1 != 0, settingsVisible: mask & 2 != 0,
                    historyVisible: mask & 4 != 0, popoverShown: mask & 8 != 0,
                    overlayVisible: mask & 16 != 0, overlayIsKey: overlayIsKey
                )
                monitor.updateWindows(state)
                XCTAssertEqual(reported?.visibility, mask == 0 ? .idleForeground : .activeUI)
                XCTAssertEqual(state.holdsFocus, mask & 7 != 0 || overlayIsKey)
            }
        }
    }

    @MainActor
    func testCadenceVisibilityTracksSettingsAndHistoryWindows() {
        var changes: [MonitoringVisibility] = []
        let monitor = MacPowerActivityMonitor { changes.append($0.visibility) }
        var state = MacPowerActivityMonitor.WindowState(
            detachedVisible: false, settingsVisible: false, historyVisible: false,
            popoverShown: false, overlayVisible: false, overlayIsKey: false
        )
        monitor.updateWindows(state)
        state.settingsVisible = true
        monitor.updateWindows(state)
        state.historyVisible = true
        monitor.updateWindows(state)
        state.settingsVisible = false
        monitor.updateWindows(state)
        state.historyVisible = false
        monitor.updateWindows(state)
        XCTAssertEqual(changes, [.idleForeground, .activeUI, .idleForeground])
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
