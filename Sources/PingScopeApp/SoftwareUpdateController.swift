import Combine
import Foundation
import PingScopeCore

#if canImport(Sparkle) && !APPSTORE
import Sparkle
#endif

@MainActor
protocol SoftwareUpdating: AnyObject {
    var automaticChecksEnabled: Bool { get }
    var acceptsUpdateChecks: Bool { get }
    func requestUpdateCheck()
}

#if canImport(Sparkle) && !APPSTORE
extension SPUStandardUpdaterController: SoftwareUpdating {
    var automaticChecksEnabled: Bool { updater.automaticallyChecksForUpdates }
    var acceptsUpdateChecks: Bool { updater.canCheckForUpdates }
    func requestUpdateCheck() { checkForUpdates(nil) }
}
#endif

@MainActor
final class SoftwareUpdateController: ObservableObject {
    /// Transient action feedback ("Update check requested.", feed errors).
    /// Nil means: report the updater's live configuration instead.
    @Published private(set) var transientStatusMessage: String?
    @Published private(set) var lastCheckRequestedAt: Date?

    let feedURL: String?
    let publicKeyConfigured: Bool
    let bundleShortVersion: String
    let bundleVersion: String

    private let updaterController: (any SoftwareUpdating)?
    private let feedbackDuration: Duration
    #if canImport(Sparkle) && !APPSTORE
    private var automaticallyChecksObservation: NSKeyValueObservation?
    private var canCheckForUpdatesObservation: NSKeyValueObservation?
    #endif
    private var transientClearTask: Task<Void, Never>?

    init(
        bundle: Bundle = .main,
        updater: (any SoftwareUpdating)? = nil,
        feedbackDuration: Duration = .seconds(4)
    ) {
        self.feedbackDuration = feedbackDuration
        feedURL = bundle.object(forInfoDictionaryKey: "SUFeedURL") as? String
        let publicKey = bundle.object(forInfoDictionaryKey: "SUPublicEDKey") as? String
        publicKeyConfigured = Self.publicKeyIsConfigured(publicKey)
        bundleShortVersion = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "Unknown"
        bundleVersion = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "Unknown"

        if let updater {
            updaterController = updater
            return
        }
        #if canImport(Sparkle) && !APPSTORE
        if !UITestingEnvironment.isActive, Self.isConfigured(feedURL: feedURL, publicKey: publicKey) {
            let updaterController = SPUStandardUpdaterController(
                startingUpdater: true,
                updaterDelegate: nil,
                userDriverDelegate: nil
            )
            self.updaterController = updaterController
            // The auto-check setting changes outside our control (Sparkle's
            // first-launch prompt, the user toggling it elsewhere): observe
            // it so the status text follows the real configuration instead
            // of the value read once at init. Notify the view directly so
            // a settings change does not clear transient update feedback.
            automaticallyChecksObservation = updaterController.updater.observe(
                \.automaticallyChecksForUpdates,
                options: [.new]
            ) { [weak self] _, _ in
                Task { @MainActor [weak self] in
                    self?.objectWillChange.send()
                }
            }
            canCheckForUpdatesObservation = updaterController.updater.observe(
                \.canCheckForUpdates,
                options: [.new]
            ) { [weak self] _, _ in
                Task { @MainActor [weak self] in
                    self?.objectWillChange.send()
                }
            }
        } else {
            updaterController = nil
        }
        #else
        updaterController = nil
        #endif
    }

    /// Live status: transient action feedback while it lasts, otherwise
    /// derived from the updater's current automatic-check configuration.
    var statusMessage: String {
        if let transientStatusMessage { return transientStatusMessage }
        if let updaterController {
            return updaterController.automaticChecksEnabled
                ? "Automatic update checks are enabled."
                : "Automatic update checks are off; check manually anytime."
        }
        #if canImport(Sparkle) && !APPSTORE
        return "Set SUFeedURL and SUPublicEDKey before publishing Developer ID updates."
        #elseif APPSTORE
        return ""
        #else
        return "Update checks are unavailable in this build."
        #endif
    }

    var isAvailable: Bool { updaterController != nil }
    var canCheckForUpdates: Bool { updaterController?.acceptsUpdateChecks ?? false }

    func checkForUpdates() {
        guard let updaterController else {
            lastCheckRequestedAt = Date()
            #if canImport(Sparkle) && !APPSTORE
            setTransientStatusMessage("Software update feed is not configured for this build.")
            #elseif !APPSTORE
            setTransientStatusMessage("Update checks are unavailable in this build.")
            #endif
            return
        }
        guard updaterController.acceptsUpdateChecks else {
            setTransientStatusMessage("An update check or download is already in progress.")
            return
        }
        lastCheckRequestedAt = Date()
        setTransientStatusMessage("Update check requested.")
        updaterController.requestUpdateCheck()
    }

    private func setTransientStatusMessage(_ message: String) {
        transientStatusMessage = message
        // Feedback is transient: when the automatic-check setting does not
        // change, clear it after a short timeout so the live configuration
        // status returns instead of being hidden for the rest of the session.
        transientClearTask?.cancel()
        transientClearTask = Task { [weak self, feedbackDuration] in
            try? await Task.sleep(for: feedbackDuration)
            guard !Task.isCancelled else { return }
            self?.clearTransientStatusMessage(onlyIf: message)
        }
    }

    private func clearTransientStatusMessage(onlyIf expected: String? = nil) {
        if let expected, transientStatusMessage != expected { return }
        transientClearTask?.cancel()
        transientClearTask = nil
        transientStatusMessage = nil
    }

    nonisolated static func isConfigured(feedURL: String?, publicKey: String?) -> Bool {
        guard
            let feedURL,
            let components = URLComponents(string: feedURL),
            components.scheme?.lowercased() == "https",
            let host = components.host, !host.isEmpty,
            let publicKey = publicKey,
            publicKeyIsConfigured(publicKey)
        else {
            return false
        }
        let lowerHost = host.lowercased()
        let isPlaceholderExampleHost = lowerHost == "example.com" || lowerHost.hasSuffix(".example.com")
        return !isPlaceholderExampleHost
    }

    nonisolated static func publicKeyIsConfigured(_ publicKey: String?) -> Bool {
        guard let publicKey, !publicKey.isEmpty, !publicKey.contains("REPLACE_WITH") else { return false }
        // Ed25519 public keys are 32 raw bytes once Base64-decoded; anything
        // else can never verify an update signature (fail-closed, but noisy).
        guard let decoded = Data(base64Encoded: publicKey), decoded.count == 32 else { return false }
        return true
    }
}
