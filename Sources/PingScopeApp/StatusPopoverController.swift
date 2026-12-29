import AppKit
import PingScopeCore

/// Watches for mouse-downs delivered to other applications.
///
/// A transient popover only notices clicks that reach this app, or this app
/// resigning active. Opened from a menu bar item, neither is guaranteed, and the
/// popover then stays up when the user clicks elsewhere.
@MainActor
final class OutsideClickMonitor {
    typealias Install = (NSEvent.EventTypeMask, @escaping (NSEvent) -> Void) -> Any?

    private let install: Install
    private let remove: (Any) -> Void
    private var token: Any?

    init(
        install: @escaping Install = { NSEvent.addGlobalMonitorForEvents(matching: $0, handler: $1) },
        remove: @escaping (Any) -> Void = { NSEvent.removeMonitor($0) }
    ) {
        self.install = install
        self.remove = remove
    }

    var isMonitoring: Bool { token != nil }

    func start(onClick: @escaping @MainActor () -> Void) {
        stop()
        token = install([.leftMouseDown, .rightMouseDown, .otherMouseDown]) { _ in
            MainActor.assumeIsolated(onClick)
        }
    }

    func stop() {
        guard let token else { return }
        remove(token)
        self.token = nil
    }
}

/// Owns the menu bar popover: opening it focused, closing it when the user
/// clicks away, and giving focus back afterwards.
@MainActor
final class StatusPopoverController: NSObject, NSPopoverDelegate {
    /// The process-wide state the controller touches, replaceable in tests.
    @MainActor
    struct System {
        var frontmostApplication: () -> NSRunningApplication? = { NSWorkspace.shared.frontmostApplication }
        var activate: () -> Void = { NSApp.activate(ignoringOtherApps: true) }
        var isActive: () -> Bool = { NSApp.isActive }
        var returnFocus: (NSRunningApplication) -> Void = { application in
            NSApp.yieldActivation(to: application)
            application.activate()
        }
        var uptime: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    }

    private let system: System
    private let outsideClickMonitor: OutsideClickMonitor
    private let makeContent: () -> NSViewController
    private let contentSize: (NSScreen?) -> NSSize

    /// Whether another PingScope window that can hold keyboard focus is up.
    var hasOtherVisibleWindow: () -> Bool = { false }
    var makeDetachedWindow: () -> NSWindow? = { nil }
    var onVisibilityChange: () -> Void = {}
    var animates = true

    private var popover: NSPopover?
    private weak var replacementDetachedWindow: NSWindow?
    private var lastWillCloseUptime: TimeInterval?
    private var closedByOutsideClick = false
    private var applicationBeforePopover: NSRunningApplication?

    // The defaults are built in the body: `System` and `OutsideClickMonitor`
    // are main-actor isolated, and default-argument expressions are evaluated
    // in a nonisolated context, which Swift 6.3 (Xcode 27) rejects.
    init(
        system: System? = nil,
        outsideClickMonitor: OutsideClickMonitor? = nil,
        makeContent: @escaping () -> NSViewController,
        contentSize: @escaping (NSScreen?) -> NSSize
    ) {
        self.system = system ?? System()
        self.outsideClickMonitor = outsideClickMonitor ?? OutsideClickMonitor()
        self.makeContent = makeContent
        self.contentSize = contentSize
    }

    var isShown: Bool { popover?.isShown == true }
    var window: NSWindow? { popover?.contentViewController?.view.window }

    /// A click on the status item.
    func toggle(relativeTo anchorView: NSView) {
        if let popover, popover.isShown {
            // A popover left behind on another Space still reports isShown;
            // closing it would look like a swallowed click, so bring it here.
            let isOnActiveSpace = window?.isOnActiveSpace ?? true
            DebugLog.write("status item click closes popover onActiveSpace=\(isOnActiveSpace)")
            popover.performClose(nil)
            if isOnActiveSpace { return }
        } else if MenuBarPresentationMode.shouldSuppressPopoverReopen(
            now: system.uptime(),
            lastWillClose: lastWillCloseUptime
        ) {
            DebugLog.write("status item click already dismissed the popover")
            return
        }

        DebugLog.write("status item click opens popover")
        show(relativeTo: anchorView)
    }

    func show(relativeTo anchorView: NSView) {
        // Never orphan a previously shown popover (e.g. status-item popover
        // open, then overlay graph click calls show() directly).
        // An explicit show request replaces the prior presentation, including
        // a detached window, so the controller owns only one presentation.
        replacementDetachedWindow?.close()
        replacementDetachedWindow = nil
        // A detached popover belongs to the user: bring its window forward
        // rather than closing it and replacing it with a fresh attached one.
        if let popover, popover.isDetached, popover.isShown,
           let detachedWindow = popover.contentViewController?.view.window {
            system.activate()
            detachedWindow.makeKeyAndOrderFront(nil)
            return
        }
        // Never orphan a previously shown attached popover (e.g. status-item
        // popover open, then overlay graph click calls show() directly).
        let previousApplication = applicationBeforePopover
        let replacingShownPopover = popover?.isShown == true && popover?.isDetached == false
        if let popover {
            // Clear ownership before closing so the old popover's close
            // delegate cannot return focus while the replacement is opening.
            self.popover = nil
            outsideClickMonitor.stop()
            popover.performClose(nil)
        }
        let popover = NSPopover()
        popover.behavior = .transient
        popover.animates = animates
        popover.contentSize = contentSize(anchorView.window?.screen)
        popover.contentViewController = makeContent()
        popover.delegate = self

        if replacingShownPopover {
            // The first popover already activated PingScope; keep the app
            // that was frontmost before it for the eventual focus return.
            applicationBeforePopover = previousApplication
        } else {
            let frontmost = system.frontmostApplication()
            applicationBeforePopover = frontmost == .current ? nil : frontmost
        }
        popover.show(relativeTo: anchorView.bounds, of: anchorView, preferredEdge: .minY)
        self.popover = popover

        // A click on a menu bar item does not activate its app. Left inactive,
        // the transient popover never hears about clicks elsewhere and stays
        // up, and the first click inside lands in a window that is not key.
        system.activate()
        window?.makeKey()

        closedByOutsideClick = false
        outsideClickMonitor.start { [weak self, weak popover] in
            guard let self, let popover, self.popover === popover, popover.isShown else { return }
            DebugLog.write("outside click closes popover")
            closedByOutsideClick = true
            popover.performClose(nil)
        }
        onVisibilityChange()
    }

    func close() {
        popover?.performClose(nil)
    }

    /// Resizes the popover while it is up. Once detached, its window is the
    /// user's to size.
    func resize(using size: (NSScreen?) -> NSSize) {
        guard let popover, popover.isShown, !popover.isDetached else { return }
        popover.contentSize = size(window?.screen)
    }

    // MARK: NSPopoverDelegate

    func popoverWillClose(_ notification: Notification) {
        lastWillCloseUptime = system.uptime()
    }

    func popoverDidClose(_ notification: Notification) {
        onVisibilityChange()
        // A replaced popover finishes closing after its successor is showing.
        guard notification.object as? NSPopover === popover else { return }
        self.popover = nil
        outsideClickMonitor.stop()
        let previous = applicationBeforePopover
        applicationBeforePopover = nil
        guard let previous, MenuBarPresentationMode.shouldReturnFocusAfterPopoverCloses(
            appIsActive: system.isActive(),
            hasOtherVisibleWindow: hasOtherVisibleWindow(),
            closedByOutsideClick: closedByOutsideClick
        ) else { return }
        system.returnFocus(previous)
    }

    func popoverShouldDetach(_ popover: NSPopover) -> Bool {
        MenuBarPresentationMode.shouldAllowUserDetachForMenuPopover()
    }

    func popoverDidDetach(_ popover: NSPopover) {
        guard popover === self.popover else { return }
        finishDetach()
    }

    func detachableWindow(for popover: NSPopover) -> NSWindow? {
        guard popover === self.popover else { return nil }
        guard let window = makeDetachedWindow() else { return nil }
        replacementDetachedWindow = window
        // AppKit does not call popoverDidDetach when it uses a replacement
        // window supplied here, so run the same cleanup on this path too.
        finishDetach()
        return window
    }

    private func finishDetach() {
        DebugLog.write("menu popover detached to window")
        // The detached window is the user's to manage until an explicit show
        // request replaces it; the outside-click monitor targets the popover
        // presentation and must not keep closing/observing it.
        outsideClickMonitor.stop()
        // Once detached, the presentation is a normal window: closing it
        // later must not restore focus to the app that was frontmost when
        // the menu popover originally opened (that decision is stale and
        // would steal focus from whatever the user is doing now).
        applicationBeforePopover = nil
        onVisibilityChange()
    }
}
