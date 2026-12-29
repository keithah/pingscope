#if os(macOS)
import AppKit
import Foundation
import IOKit.ps
import PingScopeCore

/// Observes macOS power/thermal/screen state and reports a debounced
/// ``CadenceInputs`` whenever any input changes. All state is touched on the
/// main actor; `onChange` is invoked on the main actor.
@MainActor
final class MacPowerActivityMonitor {
    private let onChange: (CadenceInputs) -> Void
    private let screenLockedProvider: () -> Bool
    private let screenAsleepProvider: () -> Bool
    private var screenAsleep = false
    private var screenLocked = false
    private var uiVisible = true
    private var runLoopSource: CFRunLoopSource?
    private var lastReported: CadenceInputs?
    private var hasStarted = false

    init(
        screenLockedProvider: @escaping () -> Bool = MacPowerActivityMonitor.currentScreenLocked,
        screenAsleepProvider: @escaping () -> Bool = MacPowerActivityMonitor.currentScreenAsleep,
        onChange: @escaping (CadenceInputs) -> Void
    ) {
        self.screenLockedProvider = screenLockedProvider
        self.screenAsleepProvider = screenAsleepProvider
        self.onChange = onChange
    }

    func start() {
        guard !hasStarted else { return }
        hasStarted = true
        let workspace = NSWorkspace.shared.notificationCenter
        workspace.addObserver(self, selector: #selector(screenDidSleep), name: NSWorkspace.screensDidSleepNotification, object: nil)
        workspace.addObserver(self, selector: #selector(screenDidWake), name: NSWorkspace.screensDidWakeNotification, object: nil)

        let distributed = DistributedNotificationCenter.default()
        distributed.addObserver(self, selector: #selector(screenDidLock), name: .init("com.apple.screenIsLocked"), object: nil)
        distributed.addObserver(self, selector: #selector(screenDidUnlock), name: .init("com.apple.screenIsUnlocked"), object: nil)

        NotificationCenter.default.addObserver(self, selector: #selector(environmentChanged), name: ProcessInfo.thermalStateDidChangeNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(environmentChanged), name: Notification.Name.NSProcessInfoPowerStateDidChange, object: nil)

        // Register screen observers before sampling initial screen state.
        // The power source is read live in report() after its observer is installed.
        seedInitialScreenState()
        installPowerSourceObserver()
        report()
    }

    func stop() {
        guard hasStarted else { return }
        hasStarted = false

        NSWorkspace.shared.notificationCenter.removeObserver(self)
        DistributedNotificationCenter.default().removeObserver(self)
        NotificationCenter.default.removeObserver(self)

        if let runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), runLoopSource, .defaultMode)
            CFRunLoopSourceInvalidate(runLoopSource)
            self.runLoopSource = nil
        }
    }

    deinit {
        MainActor.assumeIsolated {
            stop()
        }
    }

    struct WindowState {
        var detachedVisible: Bool
        var settingsVisible: Bool
        var historyVisible: Bool
        var popoverShown: Bool
        var overlayVisible: Bool
        var overlayIsKey: Bool

        private var primaryVisible: Bool { detachedVisible || settingsVisible || historyVisible }
        var isVisible: Bool { primaryVisible || popoverShown || overlayVisible }
        // A persistent overlay should not prevent focus returning to the
        // previously frontmost app unless the user focused it.
        var holdsFocus: Bool { primaryVisible || overlayIsKey }
    }

    func updateWindows(_ windows: WindowState) {
        let visible = windows.isVisible
        guard uiVisible != visible else { return }
        uiVisible = visible
        report()
    }

    /// Seed current state after registering observers: a menu-bar agent launched
    /// via LoginItem while the screen is already locked/asleep otherwise
    /// reports UI-obscured=false (full cadence) until the next transition.
    private func seedInitialScreenState() {
        screenAsleep = screenAsleepProvider()
        screenLocked = screenLockedProvider()
    }

    nonisolated static func screenAsleep(
        onlineDisplayCount: UInt32,
        mainDisplayID: CGDirectDisplayID,
        isMainDisplayActive: Bool
    ) -> Bool {
        // A headless Mac has no online/main display: never seed asleep, or
        // no wake notification can ever clear the obscured cadence.
        guard onlineDisplayCount > 0, mainDisplayID != 0 else { return false }
        return !isMainDisplayActive
    }

    nonisolated private static func currentScreenAsleep() -> Bool {
        var onlineCount: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &onlineCount) == .success else { return false }
        let mainDisplayID = CGMainDisplayID()
        return screenAsleep(
            onlineDisplayCount: onlineCount,
            mainDisplayID: mainDisplayID,
            isMainDisplayActive: CGDisplayIsActive(mainDisplayID) != 0
        )
    }

    nonisolated private static func currentScreenLocked() -> Bool {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else {
            // The session dictionary itself is unavailable; log this rather
            // than silently assuming unlocked. An absent lock key inside a
            // valid dictionary is normal for an unlocked screen.
            DebugLog.write("power monitor: CGSession dictionary unavailable; assuming unlocked")
            return false
        }
        if let locked = session["CGSSessionScreenIsLocked"] as? Bool { return locked }
        if let locked = session["kCGSSessionScreenIsLocked"] as? Bool { return locked }
        return false
    }

    @objc func screenDidSleep() { screenAsleep = true; report() }
    @objc func screenDidWake() { screenAsleep = false; report() }
    @objc func screenDidLock() { screenLocked = true; report() }
    @objc func screenDidUnlock() { screenLocked = false; report() }
    @objc private func environmentChanged() { report() }

    private func installPowerSourceObserver() {
        let context = Unmanaged.passUnretained(self).toOpaque()
        guard let source = IOPSNotificationCreateRunLoopSource({ context in
            guard let context else { return }
            let monitor = Unmanaged<MacPowerActivityMonitor>.fromOpaque(context).takeUnretainedValue()
            Task { @MainActor in monitor.report() }
        }, context)?.takeRetainedValue() else { return }
        runLoopSource = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .defaultMode)
    }

    private func currentPowerSource() -> PowerSource {
        guard let snapshot = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let type = IOPSGetProvidingPowerSourceType(snapshot)?.takeUnretainedValue() as String? else {
            return .unknown
        }
        switch type {
        case kIOPMACPowerKey, kIOPMUPSPowerKey: return .ac
        case kIOPMBatteryPowerKey: return .battery
        default: return .unknown
        }
    }

    private func currentThermalTier() -> ThermalTier {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: return .nominal
        case .fair: return .fair
        case .serious: return .serious
        case .critical: return .critical
        @unknown default: return .nominal
        }
    }

    private func report() {
        let inputs = CadenceInputs.combining(
            screenObscured: screenAsleep || screenLocked,
            uiVisible: uiVisible,
            appBackgrounded: false, // a menu-bar agent is never "backgrounded" in the iOS sense
            powerSource: currentPowerSource(),
            isLowPowerMode: ProcessInfo.processInfo.isLowPowerModeEnabled,
            thermalTier: currentThermalTier()
        )
        guard inputs != lastReported else { return }
        lastReported = inputs
        onChange(inputs)
    }
}
#endif
