import Foundation
import PingScopeCore

public protocol PingScopeCloudSyncControlling: Sendable {
    func setEnabled(_ enabled: Bool, hosts: [HostConfig]) async
    func status() async -> PingScopeCloudSyncStatus
}

extension PingScopeCloudSyncService: PingScopeCloudSyncControlling {}

public struct PingScopeCloudSyncActivationState: Equatable, Sendable {
    public let isEnabled: Bool
    public let statusText: String
    /// A paused startup can keep the user's opt-in for the next launch.
    /// In that case the stopped engine's status would hide the retry message.
    public let shouldObserveStatus: Bool

    public init(isEnabled: Bool, statusText: String) {
        self.isEnabled = isEnabled
        self.statusText = statusText
        self.shouldObserveStatus = false
    }

    fileprivate init(startedWith status: PingScopeCloudSyncStatus) {
        self.isEnabled = true
        self.statusText = status.settingsText
        self.shouldObserveStatus = true
    }
}

public actor PingScopeCloudSyncActivationController {
    public static let defaultMaximumAutomaticStartFailures = 3

    private let service: any PingScopeCloudSyncControlling
    private let defaults: UserDefaults
    private let maximumAutomaticStartFailures: Int
    private var activationGeneration: UInt64 = 0

    public init(
        service: any PingScopeCloudSyncControlling,
        defaultsSuiteName: String? = nil,
        maximumAutomaticStartFailures: Int = defaultMaximumAutomaticStartFailures
    ) {
        self.service = service
        self.defaults = defaultsSuiteName.flatMap(UserDefaults.init(suiteName:)) ?? .standard
        self.maximumAutomaticStartFailures = max(1, maximumAutomaticStartFailures)
    }

    public func activatePersisted(hosts: [HostConfig]) async -> PingScopeCloudSyncActivationState {
        activationGeneration &+= 1
        let generation = activationGeneration
        guard PingScopeCloudSyncPreference.isEnabled(in: defaults) else {
            await service.setEnabled(false, hosts: hosts)
            return PingScopeCloudSyncActivationState(isEnabled: false, statusText: "Off")
        }
        let failureCount = defaults.integer(
            forKey: PingScopeCloudSyncPreference.automaticStartFailureCountKey
        )
        guard failureCount < maximumAutomaticStartFailures else {
            defaults.set(false, forKey: PingScopeCloudSyncPreference.enabledKey)
            await service.setEnabled(false, hosts: hosts)
            return PingScopeCloudSyncActivationState(
                isEnabled: false,
                statusText: "iCloud sync stayed off after repeated startup failures. Turn it on again to retry."
            )
        }
        let prearmedFailureCount = failureCount + 1
        defaults.set(
            prearmedFailureCount,
            forKey: PingScopeCloudSyncPreference.automaticStartFailureCountKey
        )
        defaults.synchronize()
        return await attemptEnable(
            hosts: hosts,
            automaticFailureCount: prearmedFailureCount,
            generation: generation
        )
    }

    public func setEnabledByUser(
        _ enabled: Bool,
        hosts: [HostConfig]
    ) async -> PingScopeCloudSyncActivationState {
        activationGeneration &+= 1
        let generation = activationGeneration
        defaults.set(0, forKey: PingScopeCloudSyncPreference.automaticStartFailureCountKey)
        guard enabled else {
            defaults.set(false, forKey: PingScopeCloudSyncPreference.enabledKey)
            await service.setEnabled(false, hosts: hosts)
            return PingScopeCloudSyncActivationState(isEnabled: false, statusText: "Off")
        }
        PingScopeCloudSyncPreference.recordConsent(true, in: defaults)
        return await attemptEnable(
            hosts: hosts,
            automaticFailureCount: nil,
            generation: generation
        )
    }

    private func attemptEnable(
        hosts: [HostConfig],
        automaticFailureCount: Int?,
        generation: UInt64
    ) async -> PingScopeCloudSyncActivationState {
        await service.setEnabled(true, hosts: hosts)
        guard generation == activationGeneration else {
            return currentPersistedState()
        }
        let status = await service.status()
        guard generation == activationGeneration else {
            return currentPersistedState()
        }
        // Startup can race a purge delivered during the engine's initial fetch.
        if defaults.bool(forKey: PingScopeCloudSyncPreference.requiresConsentKey) {
            return currentPersistedState()
        }
        switch status {
        case .idle, .syncing:
            defaults.set(0, forKey: PingScopeCloudSyncPreference.automaticStartFailureCountKey)
            defaults.set(true, forKey: PingScopeCloudSyncPreference.enabledKey)
            return PingScopeCloudSyncActivationState(startedWith: status)
        case .accountUnavailable:
            return await parkDisabled(
                message: "Private iCloud account unavailable",
                hosts: hosts,
                automaticFailureCount: automaticFailureCount,
                generation: generation
            )
        case let .failed(message):
            return await parkDisabled(
                message: message,
                hosts: hosts,
                automaticFailureCount: automaticFailureCount,
                generation: generation
            )
        case .off, .checkingAccount:
            return await parkDisabled(
                message: "iCloud sync did not finish starting",
                hosts: hosts,
                automaticFailureCount: automaticFailureCount,
                generation: generation
            )
        }
    }

    private func parkDisabled(
        message: String,
        hosts: [HostConfig],
        automaticFailureCount: Int?,
        generation: UInt64
    ) async -> PingScopeCloudSyncActivationState {
        DebugLog.write("iCloud sync activation parked disabled: \(message)")
        guard generation == activationGeneration else {
            return currentPersistedState()
        }
        // Manual enables (nil count) are the user's explicit preference: a
        // transient failure parks the runtime but must not silently turn
        // the preference off — that is reserved for repeated AUTOMATIC
        // startup failures reaching the threshold.
        let reachedAutomaticFailureThreshold = automaticFailureCount.map {
            $0 >= maximumAutomaticStartFailures
        } ?? false
        defaults.set(
            !reachedAutomaticFailureThreshold,
            forKey: PingScopeCloudSyncPreference.enabledKey
        )
        await service.setEnabled(false, hosts: hosts)
        // A purge can revoke consent while the service is stopping, without
        // starting another activation on this controller.
        guard generation == activationGeneration,
              !defaults.bool(forKey: PingScopeCloudSyncPreference.requiresConsentKey) else {
            return currentPersistedState()
        }
        let action = reachedAutomaticFailureThreshold
            ? "was turned off because it failed to start"
            : "is paused after a startup failure and will retry next launch"
        // The stored preference is kept on below the automatic-failure
        // threshold (and for manual enables); report that preference so the
        // toggle matches what will run next launch.
        let reportedEnabled = !reachedAutomaticFailureThreshold
        return PingScopeCloudSyncActivationState(
            isEnabled: reportedEnabled,
            statusText: "iCloud sync \(action): \(message)"
        )
    }

    private func currentPersistedState() -> PingScopeCloudSyncActivationState {
        let isEnabled = PingScopeCloudSyncPreference.isEnabled(in: defaults)
        return PingScopeCloudSyncActivationState(
            isEnabled: isEnabled,
            statusText: isEnabled ? "Checking iCloud account…" : "Off"
        )
    }
}
