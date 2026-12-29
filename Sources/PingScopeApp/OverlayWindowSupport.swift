import AppKit
import PingScopeCore
import SwiftUI

/// Expose the SwiftUI legend button's actual bounds to the AppKit overlay.
/// The marker does not handle clicks or affect the legend's layout.
struct OverlayLegendAddress: NSViewRepresentable {
    let address: String

    final class Marker: NSView {
        var address = ""

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            (window as? OverlayWindow)?.legendMarkers.add(self)
        }
    }

    func makeNSView(context: Context) -> Marker { Marker() }

    func updateNSView(_ view: Marker, context: Context) {
        view.address = address
    }
}

final class OverlayWindow: NSPanel {
    fileprivate let legendMarkers = NSHashTable<OverlayLegendAddress.Marker>.weakObjects()

    func legendAddress(at point: NSPoint) -> String? {
        legendMarkers.allObjects.first { marker in
            marker.window === self && !marker.isHiddenOrHasHiddenAncestor && !marker.address.isEmpty
                && marker.bounds.intersection(marker.visibleRect).contains(marker.convert(point, from: nil))
        }?.address
    }

    /// Pointer travel before a press becomes a drag rather than a click.
    static let dragThreshold: CGFloat = 4

    /// Screen position of the pointer. Event locations are relative to a window
    /// that is itself moving, so they cannot drive the drag.
    var mouseLocation: () -> NSPoint = { NSEvent.mouseLocation }
    private var press: (mouse: NSPoint, origin: NSPoint)?
    private var isDragging = false

    init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.titled, .fullSizeContentView, .resizable, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        isOpaque = false
        backgroundColor = .clear
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        standardWindowButton(.closeButton)?.isHidden = true
        standardWindowButton(.miniaturizeButton)?.isHidden = true
        standardWindowButton(.zoomButton)?.isHidden = true
        level = .normal
        // NSPanel defaults this to true (NSWindow defaults false); the
        // persistent overlay must stay visible when PingScope deactivates.
        hidesOnDeactivate = false
        collectionBehavior = [.fullScreenAuxiliary]
        isMovableByWindowBackground = false
        ignoresMouseEvents = false
        hasShadow = true
        minSize = NSSize(width: 150, height: 54)
        enableFreeformResize()
    }

    func enableFreeformResize() {
        styleMask.insert(.resizable)
        aspectRatio = .zero
        contentAspectRatio = .zero
        resizeIncrements = NSSize(width: 1, height: 1)
    }

    // Key-capable so Full Keyboard Access/Tab can reach the host selector
    // and buttons inside the overlay (mouse-only interaction made them
    // keyboard-inaccessible). Dragging is intercepted in sendEvent before
    // AppKit hit-testing, so this does not affect move behavior.
    override var canBecomeKey: Bool { true }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .rightMouseDown,
           let presenter = contentView as? OverlayContextMenuPresenting {
            presenter.presentOverlayContextMenu(with: event)
            return
        }
        guard !moveWindow(with: event) else { return }
        super.sendEvent(event)
    }

    /// Drags the overlay from anywhere in its content. The content is a SwiftUI
    /// hosting view full of tap targets, which never counts as window
    /// background, so AppKit's own background dragging does not start there.
    /// Presses AppKit tracks itself (buttons, resize edges) never get this far:
    /// their mouse-down swallows the drag events.
    private func moveWindow(with event: NSEvent) -> Bool {
        switch event.type {
        case .leftMouseDown:
            press = (mouseLocation(), frame.origin)
            isDragging = false
            return false
        case .leftMouseDragged:
            guard let press else { return false }
            let mouse = mouseLocation()
            let offset = NSPoint(x: mouse.x - press.mouse.x, y: mouse.y - press.mouse.y)
            guard isDragging || hypot(offset.x, offset.y) >= Self.dragThreshold else { return false }
            isDragging = true
            setFrameOrigin(NSPoint(x: press.origin.x + offset.x, y: press.origin.y + offset.y))
            return true
        case .leftMouseUp:
            defer {
                press = nil
                isDragging = false
            }
            guard isDragging else { return false }
            endPressWithoutClick(event)
            return true
        default:
            return false
        }
    }

    /// The window followed the pointer, so to the content the release looks like
    /// it landed where the press began: a click. Deliver it far outside instead,
    /// which ends the press for AppKit views and SwiftUI gestures alike.
    private func endPressWithoutClick(_ event: NSEvent) {
        guard let release = NSEvent.mouseEvent(
            with: .leftMouseUp,
            location: NSPoint(x: -10_000, y: -10_000),
            modifierFlags: event.modifierFlags,
            timestamp: event.timestamp,
            windowNumber: windowNumber,
            context: nil,
            eventNumber: event.eventNumber,
            clickCount: 0,
            pressure: 0
        ) else { return }
        super.sendEvent(release)
    }
}

@MainActor
private protocol OverlayContextMenuPresenting: AnyObject {
    func presentOverlayContextMenu(with event: NSEvent)
}

/// Hosting view that accepts the first mouse click while the window is
/// inactive, so making the overlay window key-capable (keyboard access)
/// does not swallow the first click into window activation.
///
/// Concrete `AnyView` (not generic over `Content`) because a generic subclass
/// of `NSHostingView` crashes the Swift 6.2 optimizer in Release builds.
private final class OverlayHostingView: NSHostingView<AnyView> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }
}

final class OverlayContainerView: NSView {
    private let hostingView: OverlayHostingView
    private let isCompact: () -> Bool
    private let hostOptions: () -> [(UUID, String, Bool)]
    private let onToggleCompact: () -> Void
    private let onDetails: () -> Void
    private let onSettings: () -> Void
    private let onClose: () -> Void
    private let onSelectHost: (UUID) -> Void
    private let onSelectAllHosts: () -> Void
    private let showsAllHosts: () -> Bool
    private let showsLegend: () -> Bool
    private let onToggleLegend: () -> Void
    private let primaryAddress: () -> String
    private let graphClickView: OverlayGraphClickView
    private var compactButton: NSButton?
    private var settingsButton: NSButton?
    private var closeButton: NSButton?

    init(
        rootView: some View,
        isCompact: @escaping () -> Bool,
        hostOptions: @escaping () -> [(UUID, String, Bool)],
        onToggleCompact: @escaping () -> Void,
        onDetails: @escaping () -> Void,
        onSettings: @escaping () -> Void,
        onClose: @escaping () -> Void,
        onSelectHost: @escaping (UUID) -> Void,
        onSelectAllHosts: @escaping () -> Void,
        showsAllHosts: @escaping () -> Bool,
        showsLegend: @escaping () -> Bool,
        onToggleLegend: @escaping () -> Void,
        primaryAddress: @escaping () -> String = { "" },
        capturesGraphClicks: @escaping () -> Bool = { true }
    ) {
        self.hostingView = OverlayHostingView(rootView: AnyView(rootView))
        self.isCompact = isCompact
        self.hostOptions = hostOptions
        self.onToggleCompact = onToggleCompact
        self.onDetails = onDetails
        self.onSettings = onSettings
        self.onClose = onClose
        self.onSelectHost = onSelectHost
        self.onSelectAllHosts = onSelectAllHosts
        self.showsAllHosts = showsAllHosts
        self.showsLegend = showsLegend
        self.onToggleLegend = onToggleLegend
        self.primaryAddress = primaryAddress
        self.graphClickView = OverlayGraphClickView(onClick: onDetails)
        super.init(frame: .zero)

        wantsLayer = true
        addSubview(hostingView)
        hostingView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            hostingView.leadingAnchor.constraint(equalTo: leadingAnchor),
            hostingView.trailingAnchor.constraint(equalTo: trailingAnchor),
            hostingView.topAnchor.constraint(equalTo: topAnchor),
            hostingView.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])

        addSubview(graphClickView)
        graphClickView.translatesAutoresizingMaskIntoConstraints = false

        NSLayoutConstraint.activate([
            graphClickView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            graphClickView.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            graphClickView.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),
            graphClickView.heightAnchor.constraint(equalTo: heightAnchor, multiplier: isCompact() ? 0.78 : 0.42)
        ])
        graphClickView.onRightClick = { [weak self] event in
            self?.presentOverlayContextMenu(with: event)
        }
        graphClickView.capturesClicks = capturesGraphClicks

        if !isCompact() {
            let compactButton = makeButton(
                symbolName: "arrow.up.left.and.arrow.down.right",
                tooltip: "Compact overlay",
                action: #selector(toggleCompact)
            )
            let settingsButton = makeButton(symbolName: "gearshape", tooltip: "Open settings", action: #selector(openSettings))
            let closeButton = makeButton(symbolName: "xmark", tooltip: "Close overlay", action: #selector(closeOverlay))
            self.compactButton = compactButton
            self.settingsButton = settingsButton
            self.closeButton = closeButton
            addSubview(compactButton)
            addSubview(settingsButton)
            addSubview(closeButton)

            NSLayoutConstraint.activate([
                closeButton.topAnchor.constraint(equalTo: topAnchor, constant: 4),
                closeButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
                settingsButton.centerYAnchor.constraint(equalTo: closeButton.centerYAnchor),
                settingsButton.trailingAnchor.constraint(equalTo: closeButton.leadingAnchor, constant: -1),
                compactButton.centerYAnchor.constraint(equalTo: closeButton.centerYAnchor),
                compactButton.trailingAnchor.constraint(equalTo: settingsButton.leadingAnchor, constant: -1)
            ])
        }
    }

    required init?(coder: NSCoder) {
        nil
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override func rightMouseDown(with event: NSEvent) {
        DebugLog.write("overlay context menu requested")
        showContextMenu(with: event)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        contextMenu(for: event)
    }

    private func showContextMenu(with event: NSEvent) {
        NSMenu.popUpContextMenu(contextMenu(for: event), with: event, for: self)
    }

    private func contextMenu(for event: NSEvent) -> NSMenu {
        let menu = NSMenu()
        let legendAddress = (window as? OverlayWindow)?.legendAddress(at: event.locationInWindow)
        let address = showsAllHosts() ? legendAddress ?? "" : primaryAddress()
        if !address.isEmpty {
            // Keep the exact address displayed when the menu was opened.
            menu.addItem(withTitle: "Copy \(address)", action: #selector(copyAddress(_:)), keyEquivalent: "")
                .representedObject = address
            menu.addItem(withTitle: "Open \(address)", action: #selector(openAddress(_:)), keyEquivalent: "")
                .representedObject = address
            menu.addItem(.separator())
        }
        let compactTitle = isCompact() ? "Expanded Overlay" : "Compact Overlay"
        menu.addItem(NSMenuItem(title: compactTitle, action: #selector(toggleCompact), keyEquivalent: ""))
        let hosts = hostOptions()
        if hosts.count > 1 {
            let legendItem = NSMenuItem(title: showsLegend() ? "Hide Legend" : "Show Legend", action: #selector(toggleLegend), keyEquivalent: "")
            legendItem.target = self
            legendItem.isEnabled = showsAllHosts()
            menu.addItem(legendItem)

            let hostItem = NSMenuItem(title: "Host", action: nil, keyEquivalent: "")
            let hostMenu = NSMenu()
            let allItem = NSMenuItem(title: "All Hosts", action: #selector(selectAllHosts), keyEquivalent: "")
            allItem.target = self
            allItem.state = showsAllHosts() ? .on : .off
            hostMenu.addItem(allItem)
            hostMenu.addItem(.separator())
            for (index, host) in hosts.enumerated() {
                let item = NSMenuItem(title: host.1, action: #selector(selectHost(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = host.0
                item.state = host.2 ? .on : .off
                if showsAllHosts() {
                    item.attributedTitle = NSAttributedString(
                        string: host.1,
                        attributes: [.foregroundColor: NSColor.graphPaletteColor(index: index)]
                    )
                }
                hostMenu.addItem(item)
            }
            hostItem.submenu = hostMenu
            menu.addItem(hostItem)
        }
        menu.addItem(NSMenuItem(title: "Open Popover", action: #selector(openDetails), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Settings...", action: #selector(openSettings), keyEquivalent: ","))
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Close Overlay", action: #selector(closeOverlay), keyEquivalent: ""))
        menu.items.forEach { $0.target = self }
        return menu
    }

    private func makeButton(symbolName: String, tooltip: String, action: Selector) -> NSButton {
        let button = NSButton()
        button.isBordered = false
        button.bezelStyle = .regularSquare
        button.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: tooltip)
        button.imagePosition = .imageOnly
        button.target = self
        button.action = action
        button.toolTip = tooltip
        button.setAccessibilityLabel(tooltip)
        button.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            button.widthAnchor.constraint(equalToConstant: 20),
            button.heightAnchor.constraint(equalToConstant: 20)
        ])
        return button
    }

    @objc private func copyAddress(_ item: NSMenuItem) {
        guard let address = item.representedObject as? String else { return }
        PingScopeAddressActions.copyToClipboard(address)
    }

    @objc private func openAddress(_ item: NSMenuItem) {
        guard let address = item.representedObject as? String else { return }
        PingScopeAddressActions.open(address)
    }

    @objc private func toggleCompact() {
        DebugLog.write("overlay context compact fired")
        onToggleCompact()
    }

    @objc private func openDetails() {
        DebugLog.write("overlay context details fired")
        onDetails()
    }

    @objc private func selectHost(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID else { return }
        DebugLog.write("overlay context host selected id=\(id.uuidString)")
        onSelectHost(id)
    }

    @objc private func selectAllHosts() {
        DebugLog.write("overlay context all hosts selected")
        onSelectAllHosts()
    }

    @objc private func toggleLegend() {
        DebugLog.write("overlay context legend toggled")
        onToggleLegend()
    }

    @objc private func openSettings() {
        DebugLog.write("overlay context settings fired")
        onSettings()
    }

    @objc private func closeOverlay() {
        DebugLog.write("overlay context close fired")
        onClose()
    }
}

extension OverlayContainerView: OverlayContextMenuPresenting {
    func presentOverlayContextMenu(with event: NSEvent) {
        DebugLog.write("overlay context menu requested")
        NSMenu.popUpContextMenu(contextMenu(for: event), with: event, for: self)
    }
}

final class OverlayGraphClickView: NSView {
    private let onClick: () -> Void
    var onRightClick: ((NSEvent) -> Void)?
    /// Ring mode has no graph under this zone; capturing there would steal
    /// clicks from the SwiftUI content (e.g. the copyable address button).
    var capturesClicks: () -> Bool = { true }
    private var mouseDownLocation: NSPoint?
    private var hasHandledMouseUp = false

    init(onClick: @escaping () -> Void) {
        self.onClick = onClick
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) {
        nil
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard capturesClicks(), let hit = super.hitTest(point) else { return nil }
        if let overlay = window as? OverlayWindow, let superview,
           overlay.legendAddress(at: superview.convert(point, to: nil)) != nil {
            return nil
        }
        return hit
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }

    override func mouseDown(with event: NSEvent) {
        mouseDownLocation = event.locationInWindow
        hasHandledMouseUp = false
    }

    override func mouseUp(with event: NSEvent) {
        guard !hasHandledMouseUp else { return }
        hasHandledMouseUp = true
        let start = mouseDownLocation ?? event.locationInWindow
        let end = event.locationInWindow
        let distance = hypot(end.x - start.x, end.y - start.y)
        guard distance < 4 else { return }
        DebugLog.write("overlay graph click fired")
        onClick()
    }

    override func rightMouseDown(with event: NSEvent) {
        onRightClick?(event)
    }
}

private extension NSColor {
    static func graphPaletteColor(index: Int) -> NSColor {
        let palette: [NSColor] = [
            .systemBlue,
            .systemGreen,
            .systemOrange,
            .systemPurple,
            .systemPink,
            .systemCyan
        ]
        return palette[index % palette.count]
    }
}
