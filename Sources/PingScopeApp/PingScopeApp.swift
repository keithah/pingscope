import AppKit
import Combine
import Darwin
import PingScopeCore
import SwiftUI

enum PingScopePrimaryWindowConfiguration {
    static let tabbingIdentifier = "com.hadm.PingScope.primary"

    @MainActor
    static func apply(to window: NSWindow) {
        window.styleMask.insert(.resizable)
        window.isReleasedWhenClosed = false
        window.hidesOnDeactivate = false
        window.tabbingIdentifier = tabbingIdentifier
        window.tabbingMode = .preferred
    }
}

@main
struct PingScopeApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        Settings {
            SettingsRootView(model: appDelegate.model)
                .environmentObject(appDelegate.softwareUpdateController)
                .frame(width: 700, height: 680)
        }
        .commands {
            CommandGroup(after: .newItem) {
                Button("History") {
                    appDelegate.openHistory()
                }
                .keyboardShortcut("h", modifiers: [.command, .shift])
            }
            CommandGroup(replacing: .appSettings) {
                Button("Settings...") {
                    appDelegate.openSettings()
                }
                .keyboardShortcut(",", modifiers: [.command])
            }
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    static weak var shared: AppDelegate?

    let model = PingScopeModel()
    let softwareUpdateController = SoftwareUpdateController()
    private lazy var overlayViewModel = OverlayPresentationViewModel(model: model)
    private lazy var statusPopoverViewModel = StatusPopoverPresentationViewModel(model: model)
    private var statusItem: NSStatusItem?
    private var statusItemView: MenuBarStatusView?
    private lazy var statusPopover = makeStatusPopoverController()
    private var detachedPopoverWindow: NSWindow?
    private var overlayController: NSWindowController?
    private var settingsWindowController: NSWindowController?
    private var historyWindowController: NSWindowController?
    private var lastExpandedOverlayFrame: NSRect?
    private var instanceLockFD: Int32 = -1
    private var wakeObserver: NSObjectProtocol?
    private var sleepObserver: NSObjectProtocol?
    private var screenObserver: NSObjectProtocol?
    private var powerMonitor: MacPowerActivityMonitor?
    private var cadenceUpdateTask: Task<Void, Never>?
    private var pendingCadenceInputs: CadenceInputs?
    private var isPresentationRefreshDeferred = false
    private var hostRowCountObserver: AnyCancellable?

    func applicationDidFinishLaunching(_ notification: Notification) {
        Self.shared = self
        guard acquireSingleInstanceLock() else {
            NSApp.terminate(nil)
            return
        }
        DebugLog.write("launch flavor=\(BuildFlavor.current) sandboxed=\(ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] != nil)")
        NSApp.setActivationPolicy(.accessory)
        installStatusItem()
        model.start()
        startPowerMonitor()
        model.onMenuStateChanged = { [weak self] state in
            self?.renderMenuState(state)
        }
        model.onPresentationChanged = { [weak self] in
            self?.refreshPresentationViewModels()
        }
        model.onOverlayGraphClicked = { [weak self] in
            self?.openPopoverFromOverlay()
        }
        observeStatusHostRowCount()
        if Self.launchesWindowed {
            DispatchQueue.main.async { [weak self] in
                self?.openWindowedStatusInterface()
            }
        }
        if model.overlayVisible {
            showOverlay()
        }
        installPowerObservers()
    }

    private static var launchesWindowed: Bool {
        CommandLine.arguments.contains("-windowed")
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // Await the runtime shutdown (history flush included) before letting the
        // process exit; a fire-and-forget stop loses the write buffer's pending
        // samples on every quit. The watchdog task bounds the wait so a wedged
        // flush cannot block quitting; a duplicate reply is ignored by AppKit.
        let model = model
        Task { @MainActor in
            await model.stopAndFlush()
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(3))
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        powerMonitor?.stop()
        removePowerObservers()
        releaseSingleInstanceLock()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func openSettings() {
        DebugLog.write("AppDelegate.openSettings called")
        if settingsWindowController == nil {
            let view = SettingsRootView(model: model)
                .environmentObject(softwareUpdateController)
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 700, height: 680),
                styleMask: [.titled, .closable, .miniaturizable, .resizable],
                backing: .buffered,
                defer: false
            )
            window.title = "PingScope Settings"
            window.minSize = NSSize(width: 680, height: 500)
            PingScopePrimaryWindowConfiguration.apply(to: window)
            window.delegate = self
            window.contentView = NSHostingView(rootView: view)
            window.center()
            settingsWindowController = NSWindowController(window: window)
        }

        settingsWindowController?.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
        settingsWindowController?.window?.makeKeyAndOrderFront(nil)
        updatePowerMonitorUIVisibility()
    }

    func openHistory() {
        if historyWindowController == nil {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 960, height: 760),
                styleMask: [.titled, .closable, .miniaturizable, .resizable],
                backing: .buffered,
                defer: false
            )
            window.title = "PingScope History"
            window.minSize = NSSize(width: 760, height: 580)
            PingScopePrimaryWindowConfiguration.apply(to: window)
            window.delegate = self
            window.contentView = NSHostingView(rootView: HistoryWindowView(model: model))
            window.center()
            historyWindowController = NSWindowController(window: window)
        }
        // The window/controller is reused across closes and AppKit may order
        // it out without removing the SwiftUI view, so onAppear does not fire
        // on reopen. Refresh every time instead of showing the old chart.
        model.prepareHistorySurface()
        historyWindowController?.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
        historyWindowController?.window?.makeKeyAndOrderFront(nil)
        updatePowerMonitorUIVisibility()
    }

    func showOverlay() {
        DebugLog.write("AppDelegate.showOverlay called overlayControllerNil=\(overlayController == nil)")
        if overlayController == nil {
            let view = OverlayView(viewModel: overlayViewModel)
            let window = OverlayWindow(contentRect: model.overlayFrame)
            window.contentView = OverlayContainerView(
                rootView: view,
                isCompact: { [weak self] in self?.overlayViewModel.presentation.compactMode ?? false },
                hostOptions: { [weak self] in self?.overlayHostOptions() ?? [] },
                onToggleCompact: { [weak self] in self?.toggleOverlayCompactMode() },
                onDetails: { [weak self] in self?.openPopoverFromOverlay() },
                onSettings: { [weak self] in self?.openSettings() },
                onClose: { [weak self] in self?.hideOverlay() },
                onSelectHost: { [weak self] id in
                    self?.overlayViewModel.selectHost(id)
                },
                onSelectAllHosts: { [weak self] in self?.overlayViewModel.selectAllHosts() },
                showsAllHosts: { [weak self] in self?.overlayViewModel.presentation.showsAllHosts ?? false },
                showsLegend: { [weak self] in self?.overlayViewModel.presentation.showsLegend ?? false },
                onToggleLegend: { [weak self] in
                    self?.overlayViewModel.toggleLegend()
                },
                primaryAddress: { [weak self] in self?.overlayViewModel.presentation.primaryHostAddress ?? "" },
                capturesGraphClicks: { [weak self] in (self?.overlayViewModel.presentation.displayMode ?? .signal) == .signal }
            )
            window.delegate = model
            overlayController = NSWindowController(window: window)
        }
        model.overlayVisible = true
        // Refresh before showing: tick-driven refreshes skip the hidden
        // overlay, so without this it displays the previous host/latency
        // until the next probe snapshot lands.
        overlayViewModel.refresh()
        applyOverlayBehavior()
        constrainOverlayToVisibleScreen()
        // Order without making key: launch restoration must not steal keyboard
        // focus; the panel remains key-capable for user-initiated clicks/tabs.
        overlayController?.window?.orderFrontRegardless()
        updatePowerMonitorUIVisibility()
        DebugLog.write("overlay shown frame=\(String(describing: overlayController?.window?.frame))")
    }

    /// A borderless window is exempt from AppKit's automatic frame
    /// constraining, so a persisted overlay frame can be entirely off-screen
    /// after a display-configuration change (external monitor unplugged,
    /// clamshell, resolution change). The overlay then reads as enabled in
    /// Settings while nothing is visible anywhere. Clamp it back onto a
    /// screen before showing. The geometry lives in
    /// `clampedOverlayFrame(_:into:minVisible:)` so it is unit-testable.
    func constrainOverlayToVisibleScreen() {
        guard let window = overlayController?.window else { return }
        var screens = NSScreen.screens.map(\.visibleFrame)
        if let preferred = (window.screen ?? NSScreen.main)?.visibleFrame {
            screens.removeAll { $0 == preferred }
            screens.insert(preferred, at: 0)
        }
        guard let frame = clampedOverlayFrame(
            window.frame,
            into: screens,
            minVisible: CGSize(width: 60, height: 24)
        ) else { return }
        DebugLog.write("overlay frame off-screen; constrained to \(frame)")
        // Cancel any pending debounced persist of the pre-clamp frame, or it
        // would fire after this write and restore the off-screen frame.
        model.cancelPendingOverlayFramePersist()
        window.setFrame(frame, display: true)
        model.overlayFrame = frame
        UITestingEnvironment.defaults.overlayFrame = frame
    }

    func hideOverlay() {
        DebugLog.write("AppDelegate.hideOverlay called")
        model.overlayVisible = false
        overlayController?.close()
        updatePowerMonitorUIVisibility()
    }

    func resetOverlayFrame() {
        model.cancelPendingOverlayFramePersist()
        let frame = NSRect(x: 80, y: 620, width: 240, height: 96)
        model.overlayFrame = frame
        UITestingEnvironment.defaults.overlayFrame = frame
        overlayController?.window?.setFrame(frame, display: true)
    }

    func applyOverlayBehavior() {
        guard let window = overlayController?.window else { return }
        window.alphaValue = CGFloat(model.overlayOpacity)
        if model.overlayAlwaysOnTop {
            window.level = .floating
            window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            window.orderFrontRegardless()
        } else {
            window.level = .normal
            window.collectionBehavior = [.fullScreenAuxiliary]
            window.orderBack(nil)
        }
        DebugLog.write("overlay behavior applied opacity=\(model.overlayOpacity) alwaysOnTop=\(model.overlayAlwaysOnTop) level=\(window.level.rawValue)")
    }

    func applyWindowOpacity() {
        let alpha = CGFloat(model.overlayOpacity)
        overlayController?.window?.alphaValue = alpha
        statusPopover.window?.alphaValue = alpha
        DebugLog.write("window opacity applied value=\(model.overlayOpacity)")
    }

    func openPopoverFromOverlay() {
        DebugLog.write("AppDelegate.openPopoverFromOverlay called")
        guard let anchorView = overlayController?.window?.contentView else {
            showPopoverFromStatusItem()
            return
        }
        showPopover(relativeTo: anchorView)
    }

    func toggleOverlayCompactMode() {
        setOverlayCompactMode(!model.overlayCompactMode)
    }

    func setOverlayCompactMode(_ isCompact: Bool) {
        guard model.overlayCompactMode != isCompact else {
            refreshOverlayContent()
            return
        }
        model.overlayCompactMode = isCompact
        applyOverlayCompactLayout(isCompact)
    }

    func applyOverlayCompactLayout(_ isCompact: Bool) {
        resizeOverlayForCompactMode(isCompact)
        refreshOverlayContent()
    }

    private func resizeOverlayForCompactMode(_ isCompact: Bool) {
        guard let window = overlayController?.window else { return }
        let current = window.frame
        let newSize: NSSize
        if isCompact {
            lastExpandedOverlayFrame = current
            newSize = NSSize(
                width: max(150, current.width * 0.5),
                height: max(54, current.height * 0.5)
            )
        } else if let expanded = lastExpandedOverlayFrame {
            newSize = expanded.size
        } else {
            newSize = NSSize(
                width: max(240, current.width * 2),
                height: max(96, current.height * 2)
            )
        }

        let newOrigin = NSPoint(
            x: current.maxX - newSize.width,
            y: current.maxY - newSize.height
        )
        let frame = NSRect(origin: newOrigin, size: newSize)
        window.setFrame(frame, display: true, animate: false)
        model.overlayFrame = frame
    }

    private func refreshOverlayContent() {
        overlayController?.window?.contentView = OverlayContainerView(
            rootView: OverlayView(viewModel: overlayViewModel),
            isCompact: { [weak self] in self?.overlayViewModel.presentation.compactMode ?? false },
            hostOptions: { [weak self] in self?.overlayHostOptions() ?? [] },
            onToggleCompact: { [weak self] in self?.toggleOverlayCompactMode() },
            onDetails: { [weak self] in self?.openPopoverFromOverlay() },
            onSettings: { [weak self] in self?.openSettings() },
            onClose: { [weak self] in self?.hideOverlay() },
            onSelectHost: { [weak self] id in
                self?.overlayViewModel.selectHost(id)
            },
            onSelectAllHosts: { [weak self] in self?.overlayViewModel.selectAllHosts() },
            showsAllHosts: { [weak self] in self?.overlayViewModel.presentation.showsAllHosts ?? false },
            showsLegend: { [weak self] in self?.overlayViewModel.presentation.showsLegend ?? false },
            onToggleLegend: { [weak self] in
                self?.overlayViewModel.toggleLegend()
            },
            primaryAddress: { [weak self] in self?.overlayViewModel.presentation.primaryHostAddress ?? "" },
            capturesGraphClicks: { [weak self] in (self?.overlayViewModel.presentation.displayMode ?? .signal) == .signal }
        )
        applyOverlayBehavior()
    }

    private func overlayHostOptions() -> [(UUID, String, Bool)] {
        overlayViewModel.presentation.hostOptions.map { host in
            (host.id, host.name, host.isSelected)
        }
    }

    private func refreshPresentationViewModels() {
        // Probe results keep arriving on the main queue while a menu is open,
        // and re-rendering a SwiftUI Menu replaces the items of its open NSMenu
        // under the pointer (a highlighted submenu blinks on every result). Hold
        // tick-driven refreshes until the run loop leaves event tracking.
        guard RunLoop.main.currentMode != .eventTracking else {
            deferPresentationRefreshUntilTrackingEnds()
            return
        }
        if overlayController?.window?.isVisible == true {
            overlayViewModel.refresh()
        }
        if statusPopover.isShown || detachedPopoverWindow?.isVisible == true {
            statusPopoverViewModel.refresh()
        }
    }

    private func deferPresentationRefreshUntilTrackingEnds() {
        guard !isPresentationRefreshDeferred else { return }
        isPresentationRefreshDeferred = true
        RunLoop.main.perform(inModes: [.default]) { [weak self] in
            MainActor.assumeIsolated {
                self?.isPresentationRefreshDeferred = false
                self?.refreshPresentationViewModels()
            }
        }
    }

    private func installStatusItem() {
        let defaultContent = model.menuBarGlyphContent
        let item = NSStatusBar.system.statusItem(withLength: CGFloat(defaultContent.itemWidth))
        guard let button = item.button else {
            statusItem = item
            return
        }
        button.title = ""
        button.image = nil
        button.toolTip = "PingScope"
        // The custom MenuBarStatusView draws the glyph, leaving the button with
        // no title/image and therefore no accessibility handle — which makes the
        // status item invisible to AX enumeration and un-pressable by automation
        // (e.g. the menubar-ux-tester harness). Give the button an explicit AX
        // label + identifier so it can be found and opened programmatically.
        button.setAccessibilityLabel("PingScope")
        button.setAccessibilityIdentifier("pingscope.statusItem")
        button.setAccessibilityValue("closed")
        // Clicks and AXPress (how automation and assistive tech open the item)
        // all go through the button's own action. MenuBarStatusView only draws
        // and opts out of hit testing: when it handled mouseDown itself while
        // the button kept this action, one click had two routes to the toggle.
        button.target = self
        button.action = #selector(togglePopover)
        button.sendAction(on: .leftMouseDown)
        // The button never sends its action for the right mouse button.
        let secondaryClick = NSClickGestureRecognizer(target: self, action: #selector(showContextMenuFromStatusItem))
        secondaryClick.buttonMask = 0x2
        button.addGestureRecognizer(secondaryClick)
        let view = MenuBarStatusView(frame: NSRect(x: 0, y: 0, width: defaultContent.itemWidth, height: NSStatusBar.system.thickness))
        view.autoresizingMask = [.width, .height]
        view.onPrimaryClick = { [weak self] in
            self?.togglePopover()
        }
        button.addSubview(view)
        statusItemView = view
        statusItem = item
        renderMenuState(model.menuBarState)
    }

    private func renderMenuState(_ state: MenuBarState) {
        let content = model.menuBarGlyphContent
        guard statusItemView?.content != content else { return }
        if statusItem?.length != CGFloat(content.itemWidth) {
            statusItem?.length = CGFloat(content.itemWidth)
            statusItemView?.frame.size.width = CGFloat(content.itemWidth)
        }
        statusItemView?.content = content
    }

    @objc private func togglePopover() {
        guard let anchorView = statusItemView else { return }

        let event = NSApp.currentEvent
        if MenuBarPresentationMode.isControlClick(type: event?.type, modifierFlags: event?.modifierFlags ?? []) {
            showContextMenu(from: anchorView)
            return
        }

        statusPopover.toggle(relativeTo: anchorView)
    }

    private func showPopoverFromStatusItem() {
        guard let anchorView = statusItemView else { return }
        showPopover(relativeTo: anchorView)
    }

    /// Builds the shared menu-bar content view controller used by both the
    /// popover and the UI-test window, so both exercise identical UI.
    private func makeStatusContentController() -> NSViewController {
        let controller = NSHostingController(
            rootView: StatusPopoverView(
                viewModel: statusPopoverViewModel,
                onHistory: { [weak self] in
                    self?.openHistoryFromStatusContent()
                },
                onSettings: { [weak self] in
                    self?.openSettingsFromStatusContent()
                }
            )
            .environmentObject(softwareUpdateController)
        )
        controller.title = "PingScope"
        if #available(macOS 13.0, *) {
            controller.sizingOptions = []
        }
        controller.view.autoresizingMask = [.width, .height]
        return controller
    }

    private func openSettingsFromStatusContent() {
        statusPopover.close()
        if detachedPopoverWindow?.isVisible == true {
            detachedPopoverWindow?.close()
        }
        openSettings()
    }

    private func openHistoryFromStatusContent() {
        statusPopover.close()
        if detachedPopoverWindow?.isVisible == true {
            detachedPopoverWindow?.close()
        }
        openHistory()
    }

    private func showPopover(relativeTo anchorView: NSView) {
        statusPopover.show(relativeTo: anchorView)
    }

    private func makeStatusPopoverController() -> StatusPopoverController {
        let controller = StatusPopoverController(
            makeContent: { [unowned self] in makeStatusContentController() },
            contentSize: { [unowned self] screen in preferredStatusContentSize(on: screen) }
        )
        controller.hasOtherVisibleWindow = { [unowned self] in hasFocusHoldingWindow }
        controller.makeDetachedWindow = { [unowned self] in
            let window = makeDetachedStatusWindow()
            detachedPopoverWindow = window
            return window
        }
        controller.onVisibilityChange = { [unowned self] in
            updateStatusItemAccessibilityState()
            updatePowerMonitorUIVisibility()
            applyWindowOpacity()
            // The popover's window only exists once the show has gone through.
            DispatchQueue.main.async { [weak self] in
                self?.applyWindowOpacity()
            }
        }
        return controller
    }

    /// Reports whether the popover is open on the status item itself. The
    /// popover window of an accessory app is not reachable from the app's
    /// accessibility root, so assistive tech and UI tests read it here.
    private func updateStatusItemAccessibilityState() {
        guard let button = statusItem?.button else { return }
        let isOpen = statusPopover.isShown
        button.setAccessibilityExpanded(isOpen)
        button.setAccessibilityValue(isOpen ? "open" : "closed")
    }

    /// Refreshes first: the view model is not kept current while hidden.
    private func preferredStatusContentSize(on screen: NSScreen?) -> NSSize {
        statusPopoverViewModel.refresh()
        return statusContentSize(hostRowCount: statusPopoverViewModel.presentation.hostRowCount, on: screen)
    }

    private func statusContentSize(hostRowCount: Int, on screen: NSScreen?) -> NSSize {
        let visibleHeight = (screen ?? NSScreen.main)?.visibleFrame.height ?? .greatestFiniteMagnitude
        return MenuBarPresentationMode.statusContentSize(
            hostRowCount: hostRowCount,
            availableHeight: visibleHeight - MenuBarPresentationMode.statusContentScreenMargin
        )
    }

    /// Keeps an open popover sized to its host rows when the selection switches
    /// between one host and All Hosts.
    private func observeStatusHostRowCount() {
        hostRowCountObserver = statusPopoverViewModel.$presentation
            .map(\.hostRowCount)
            .removeDuplicates()
            .sink { [weak self] hostRowCount in
                guard let self else { return }
                statusPopover.resize { screen in
                    self.statusContentSize(hostRowCount: hostRowCount, on: screen)
                }
            }
    }

    private func openWindowedStatusInterface() {
        statusPopover.close()
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        if let window = detachedPopoverWindow, window.isVisible {
            window.makeKeyAndOrderFront(nil)
            updatePowerMonitorUIVisibility()
            return
        }
        let window = makeDetachedStatusWindow()
        detachedPopoverWindow = window
        window.center()
        window.makeKeyAndOrderFront(nil)
        updatePowerMonitorUIVisibility()
    }

    private func makeDetachedStatusWindow() -> NSWindow {
        let contentSize = preferredStatusContentSize(on: NSScreen.main)
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: contentSize),
            styleMask: MenuBarPresentationMode.detachedPopoverWindowStyleMask,
            backing: .buffered,
            defer: false
        )
        window.title = "PingScope"
        window.backgroundColor = .windowBackgroundColor
        window.contentViewController = makeStatusContentController()
        if let contentView = window.contentView {
            window.contentViewController?.view.frame = contentView.bounds
            window.contentViewController?.view.autoresizingMask = [.width, .height]
        }
        window.minSize = MenuBarPresentationMode.statusContentMinimumSize
        window.isReleasedWhenClosed = false
        window.delegate = self
        DispatchQueue.main.async { [weak window] in
            window?.setContentSize(contentSize)
        }
        return window
    }

    func windowWillClose(_ notification: Notification) {
        if let window = notification.object as? NSWindow,
           window === settingsWindowController?.window {
            window.makeFirstResponder(nil)
        }
        DispatchQueue.main.async { [weak self] in
            self?.updatePowerMonitorUIVisibility()
        }
    }

    private func startPowerMonitor() {
        let monitor = MacPowerActivityMonitor { [weak self] inputs in
            guard let self else { return }
            DebugLog.write("cadence inputs visibility=\(inputs.visibility) power=\(inputs.powerSource) lowPower=\(inputs.isLowPowerMode) thermal=\(inputs.thermalTier) multiplier=\(inputs.multiplier)")
            self.enqueueCadenceInputs(inputs)
        }
        monitor.start()
        powerMonitor = monitor
        updatePowerMonitorUIVisibility()
    }

    private func enqueueCadenceInputs(_ inputs: CadenceInputs) {
        pendingCadenceInputs = inputs
        guard cadenceUpdateTask == nil else { return }
        cadenceUpdateTask = Task { [weak self] in
            while let self, let next = self.pendingCadenceInputs {
                self.pendingCadenceInputs = nil
                await self.model.applyCadenceInputs(next)
            }
            self?.cadenceUpdateTask = nil
        }
    }

    /// Windows that can hold keyboard focus. The overlay blocks focus
    /// restoration only while it is the key window: a passive visible overlay
    /// did not take focus, so closing the popover should still hand it back.
    /// Other windows that can hold keyboard focus, independent of the overlay.
    private var hasVisiblePrimaryWindow: Bool {
        detachedPopoverWindow?.isVisible == true
            || settingsWindowController?.window?.isVisible == true
            || historyWindowController?.window?.isVisible == true
    }

    /// A window currently holding keyboard focus. The persistent overlay is
    /// only counted when it is actually key (the user clicked/tabbed into it),
    /// so an always-on overlay does not stop a closing popover from returning
    /// focus to the previously frontmost app.
    private var hasFocusHoldingWindow: Bool {
        hasVisiblePrimaryWindow || overlayController?.window?.isKeyWindow == true
    }

    private func updatePowerMonitorUIVisibility() {
        let isVisible = overlayController?.window?.isVisible == true
            || statusPopover.isShown
            || hasVisiblePrimaryWindow
        powerMonitor?.setUIVisible(isVisible)
    }

    @objc private func showContextMenuFromStatusItem() {
        guard let anchorView = statusItemView else { return }
        showContextMenu(from: anchorView)
    }

    private func showContextMenu(from view: NSView) {
        let menu = NSMenu()
        menu.addItem(NSMenuItem(title: "Show Overlay", action: #selector(openOverlayFromMenu), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "History...", action: #selector(openHistoryFromMenu), keyEquivalent: ""))
        #if !APPSTORE
            if softwareUpdateController.isAvailable {
                menu.addItem(NSMenuItem(title: "Check for Updates...", action: #selector(checkForUpdatesFromMenu), keyEquivalent: ""))
            }
        #endif
        menu.addItem(NSMenuItem(title: "Settings...", action: #selector(openSettingsFromMenu), keyEquivalent: ","))
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit PingScope", action: #selector(quit), keyEquivalent: "q"))
        menu.items.forEach { $0.target = self }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: view.bounds.minY), in: view)
    }

    @objc private func openOverlayFromMenu() {
        showOverlay()
    }

    @objc private func openSettingsFromMenu() {
        openSettings()
    }

    @objc private func openHistoryFromMenu() {
        openHistory()
    }

    #if !APPSTORE
        @objc private func checkForUpdatesFromMenu() {
            softwareUpdateController.checkForUpdates()
        }
    #endif

    @objc private func quit() {
        NSApp.terminate(nil)
    }

    private func acquireSingleInstanceLock() -> Bool {
        if UITestingEnvironment.isActive {
            return UITestingEnvironment.ownsInstanceLock
        }
        let path = (NSTemporaryDirectory() as NSString).appendingPathComponent("com.pingscope.fresh.lock")
        instanceLockFD = open(path, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
        guard instanceLockFD >= 0 else { return true }
        return flock(instanceLockFD, LOCK_EX | LOCK_NB) == 0
    }

    private func releaseSingleInstanceLock() {
        guard instanceLockFD >= 0 else { return }
        flock(instanceLockFD, LOCK_UN)
        close(instanceLockFD)
        instanceLockFD = -1
    }

    private func installPowerObservers() {
        let center = NSWorkspace.shared.notificationCenter
        let model = model
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { _ in
            Task { @MainActor in
                guard let delegate = AppDelegate.shared, delegate.model.overlayVisible else { return }
                delegate.constrainOverlayToVisibleScreen()
            }
        }
        wakeObserver = center.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { _ in
            Task { @MainActor [model] in
                model.resumeMeasurementsAfterSystemChange()
            }
        }
        sleepObserver = center.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: .main
        ) { _ in
            Task { @MainActor [model] in
                model.pauseMeasurementsForSleep()
            }
        }
    }

    private func removePowerObservers() {
        let center = NSWorkspace.shared.notificationCenter
        if let wakeObserver {
            center.removeObserver(wakeObserver)
        }
        if let sleepObserver {
            center.removeObserver(sleepObserver)
        }
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
        }
    }

}

final class MenuBarStatusView: NSView {
    var content = MenuBarGlyphContent(
        latencyText: "--ms",
        dotDiameter: 8,
        itemWidth: 34,
        fontSize: 9.5,
        fontWeight: .regular,
        textBaselineY: 0,
        color: .gray,
        accessibilityLabel: "PingScope has no data"
    ) {
        didSet {
            toolTip = content.accessibilityLabel
            setAccessibilityHelp(content.accessibilityLabel)
            cachedLatencyText = Self.makeLatencyText(for: content)
            needsDisplay = true
        }
    }
    private var cachedLatencyText: NSAttributedString

    var onPrimaryClick: (() -> Void)?

    override init(frame frameRect: NSRect) {
        cachedLatencyText = Self.makeLatencyText(for: content)
        super.init(frame: frameRect)
        wantsLayer = true
        toolTip = content.accessibilityLabel
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel("PingScope")
        setAccessibilityIdentifier("pingscope.statusItem")
        setAccessibilityHelp(content.accessibilityLabel)
    }

    required init?(coder: NSCoder) {
        nil
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)

        let dotDiameter = CGFloat(content.dotDiameter)
        let dotRect = NSRect(
            x: bounds.midX - dotDiameter / 2,
            y: bounds.maxY - dotDiameter - 2,
            width: dotDiameter,
            height: dotDiameter
        )
        NSColor(statusColor: content.color).setFill()
        NSBezierPath(ovalIn: dotRect).fill()

        let textRect = NSRect(x: 0, y: CGFloat(content.textBaselineY), width: bounds.width, height: 12)
        cachedLatencyText.draw(with: textRect, options: [.usesLineFragmentOrigin])
    }

    private static func makeLatencyText(for content: MenuBarGlyphContent) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        return NSAttributedString(
            string: content.latencyText,
            attributes: [
                .font: NSFont.systemFont(ofSize: CGFloat(content.fontSize), weight: content.fontWeight.nsFontWeight),
                .foregroundColor: NSColor.labelColor,
                .paragraphStyle: paragraph
            ]
        )
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    override func accessibilityPerformPress() -> Bool {
        onPrimaryClick?()
        return true
    }
}

private extension MenuBarFontWeight {
    var nsFontWeight: NSFont.Weight {
        switch self {
        case .regular: .regular
        case .medium: .medium
        }
    }
}

private extension NSColor {
    convenience init(statusColor: StatusColor) {
        switch statusColor {
        case .gray: self.init(cgColor: NSColor.systemGray.cgColor)!
        case .green: self.init(calibratedRed: 0.38, green: 0.72, blue: 0.26, alpha: 1)
        case .yellow: self.init(cgColor: NSColor.systemYellow.cgColor)!
        case .red: self.init(cgColor: NSColor.systemRed.cgColor)!
        }
    }
}
