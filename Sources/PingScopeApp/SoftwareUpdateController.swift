import Combine
import Foundation
import PingScopeCore

#if canImport(Sparkle) && !APPSTORE
import Sparkle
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

    #if canImport(Sparkle) && !APPSTORE
    private let updaterController: SPUStandardUpdaterController?
    private var automaticallyChecksObservation: NSKeyValueObservation?
    private var canCheckForUpdatesObservation: NSKeyValueObservation?
    #endif
    private var transientClearTask: Task<Void, Never>?

    init(bundle: Bundle = .main) {
        feedURL = bundle.object(forInfoDictionaryKey: "SUFeedURL") as? String
        let publicKey = bundle.object(forInfoDictionaryKey: "SUPublicEDKey") as? String
        publicKeyConfigured = Self.publicKeyIsConfigured(publicKey)
        bundleShortVersion = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "Unknown"
        bundleVersion = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "Unknown"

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
            // of the value read once at init. Reassigning the transient
            // message (even to nil) publishes, so the view re-reads the
            // computed status.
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
        #endif
    }

    /// Live status: transient action feedback while it lasts, otherwise
    /// derived from the updater's current automatic-check configuration.
    var statusMessage: String {
        #if canImport(Sparkle) && !APPSTORE
        if let transientStatusMessage { return transientStatusMessage }
        if let updaterController {
            return updaterController.updater.automaticallyChecksForUpdates
                ? "Automatic update checks are enabled."
                : "Automatic update checks are off; check manually anytime."
        }
        return "Set SUFeedURL and SUPublicEDKey before publishing Developer ID updates."
        #elseif APPSTORE
        return transientStatusMessage ?? ""
        #else
        return transientStatusMessage ?? "Update checks are unavailable in this build."
        #endif
    }

    var isAvailable: Bool {
        #if canImport(Sparkle) && !APPSTORE
        updaterController != nil
        #else
        false
        #endif
    }

    var canCheckForUpdates: Bool {
        #if canImport(Sparkle) && !APPSTORE
        updaterController?.updater.canCheckForUpdates ?? false
        #else
        false
        #endif
    }

    func checkForUpdates() {
        #if canImport(Sparkle) && !APPSTORE
        guard let updaterController else {
            lastCheckRequestedAt = Date()
            setTransientStatusMessage("Software update feed is not configured for this build.")
            return
        }
        guard updaterController.updater.canCheckForUpdates else {
            setTransientStatusMessage("An update check or download is already in progress.")
            return
        }
        lastCheckRequestedAt = Date()
        setTransientStatusMessage("Update check requested.")
        updaterController.checkForUpdates(nil)
        #elseif APPSTORE
        lastCheckRequestedAt = Date()
        return
        #else
        lastCheckRequestedAt = Date()
        setTransientStatusMessage("Update checks are unavailable in this build.")
        #endif
    }

    private func setTransientStatusMessage(_ message: String) {
        transientStatusMessage = message
        // Feedback is transient: when the automatic-check setting does not
        // change, clear it after a short timeout so the live configuration
        // status returns instead of being hidden for the rest of the session.
        transientClearTask?.cancel()
        transientClearTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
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
