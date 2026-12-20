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
    private var screenAsleep = false
    private var screenLocked = false
    private var uiVisible = true
    private var runLoopSource: CFRunLoopSource?
    private var lastReported: CadenceInputs?
    private var hasStarted = false

    init(onChange: @escaping (CadenceInputs) -> Void) {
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

        seedInitialScreenState()

        NotificationCenter.default.addObserver(self, selector: #selector(environmentChanged), name: ProcessInfo.thermalStateDidChangeNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(environmentChanged), name: Notification.Name.NSProcessInfoPowerStateDidChange, object: nil)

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

    func setUIVisible(_ visible: Bool) {
        guard uiVisible != visible else { return }
        uiVisible = visible
        report()
    }

    /// Seed current state after registering observers: a menu-bar agent launched
    /// via LoginItem while the screen is already locked/asleep otherwise
    /// reports UI-obscured=false (full cadence) until the next transition.
    private func seedInitialScreenState() {
        screenAsleep = CGDisplayIsActive(CGMainDisplayID()) == 0
        screenLocked = Self.currentScreenLocked()
    }

    private static func currentScreenLocked() -> Bool {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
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
