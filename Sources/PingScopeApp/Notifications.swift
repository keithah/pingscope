import Foundation
import PingScopeCore
@preconcurrency import UserNotifications

enum NotificationPermissionState: String, Sendable {
    case notDetermined
    case unavailable
    case requesting
    case authorized
    case denied
    case provisional
    case unknown

    var displayName: String {
        switch self {
        case .notDetermined: "Not Requested"
        case .unavailable: "Unavailable"
        case .requesting: "Requesting..."
        case .authorized: "Allowed"
        case .denied: "Denied"
        case .provisional: "Provisional"
        case .unknown: "Unknown"
        }
    }
}

struct MacNotificationOperations: Sendable {
    var permissionState: @Sendable () async -> NotificationPermissionState
    var requestAuthorization: @Sendable () async throws -> Bool
    var add: @Sendable (UNNotificationRequest) async throws -> Void
}

typealias MacNotificationValidation = @Sendable ([AlertDecision], Bool) async -> [AlertDecision]

final class MacNotificationDispatcher: NSObject, UNUserNotificationCenterDelegate, @unchecked Sendable {
    private struct AuthorizationRequest: Sendable {
        let id = UUID()
        let result = AsyncFirstResult<Bool>()
    }

    // The dispatcher's nonisolated async methods run concurrently; the lock
    // protects both the cached center and the shared user-facing request.
    private let centerLock = NSLock()
    private var center: UNUserNotificationCenter?
    private var authorizationRequest: AuthorizationRequest?
    private var authorizationRevision: UInt64 = 0
    private let logger: (@Sendable (String) -> Void)?
    private let operations: MacNotificationOperations?

    init(
        logger: (@Sendable (String) -> Void)? = DebugLog.write,
        operations: MacNotificationOperations? = nil
    ) {
        self.logger = logger
        self.operations = operations
        super.init()
    }

    func deliver(
        _ decision: AlertDecision,
        hosts: [HostConfig],
        waitForPendingAuthorization: Bool = true
    ) async {
        await deliver([decision], hosts: hosts, waitForPendingAuthorization: waitForPendingAuthorization)
    }

    func deliver(
        _ decisions: [AlertDecision],
        hosts: [HostConfig],
        waitForPendingAuthorization: Bool = true,
        validate: MacNotificationValidation? = nil
    ) async {
        guard !decisions.isEmpty, !Task.isCancelled else { return }
        // Never fire a system permission prompt from a background
        // alert path (it can appear at arbitrary moments, e.g. a fresh
        // install's first host-down seconds after launch). The launch refresh
        // prompts once when rules are enabled and permission is undetermined;
        // otherwise authorization is requested from explicit user actions
        // (settings toggle/test). An already-open request may be awaited, but
        // delivery still requires an allowed permission state after it finishes.
        let authorization = await authorizationForDelivery(waitForPendingAuthorization: waitForPendingAuthorization)
        guard authorization.allowed, !Task.isCancelled else { return }
        let currentDecisions = await validate?(decisions, authorization.waited) ?? decisions
        guard !Task.isCancelled else { return }
        guard let operations = notificationOperationsIfAvailable() else { return }

        await withTaskGroup(of: Void.self) { group in
            for decision in currentDecisions {
                group.addTask { [logger] in
                    guard !Task.isCancelled else { return }
                    do {
                        try await operations.add(Self.notificationRequest(for: decision, hosts: hosts))
                    } catch {
                        logger?("notification delivery failed alert=\(decision) error=\(error.localizedDescription)")
                    }
                }
            }
        }
    }

    private static func notificationRequest(for decision: AlertDecision, hosts: [HostConfig]) -> UNNotificationRequest {
        let content = UNMutableNotificationContent()
        let message = NotificationMessage(decision: decision, hosts: hosts)
        content.title = message.title
        content.body = message.body
        content.sound = .default

        return UNNotificationRequest(
            identifier: "pingscope-\(UUID().uuidString)",
            content: content,
            trigger: nil
        )
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .list, .sound]
    }

    func permissionState() async -> NotificationPermissionState {
        guard let operations = notificationOperationsIfAvailable() else { return .unavailable }
        return await operations.permissionState()
    }

    func requestAuthorization() async -> Bool {
        guard !Task.isCancelled else { return false }
        guard let operations = notificationOperationsIfAvailable() else { return false }
        while !Task.isCancelled {
            let beforeRead = authorizationState()
            let state = await operations.permissionState()
            guard !Task.isCancelled else { return false }
            if Self.isAuthorized(state) { return true }
            guard state == .notDetermined || state == .unknown else { return false }
            guard let request = beforeRead.request ?? sharedAuthorizationRequest(
                using: operations,
                expectedRevision: beforeRead.revision
            ) else {
                // A completed request raced this settings read. Check the
                // actual permission again before starting another request.
                continue
            }
            do {
                let granted = try await request.result.value()
                return granted && !Task.isCancelled
            } catch {
                return false
            }
        }
        return false
    }

    func sendTestNotification() async -> Bool {
        guard await ensureAuthorization(), !Task.isCancelled else { return false }
        guard let operations = notificationOperationsIfAvailable() else { return false }

        let content = UNMutableNotificationContent()
        content.title = "PingScope Notifications"
        content.body = "This is a test notification from PingScope."
        content.sound = .default
        content.threadIdentifier = "pingscope-test"
        content.interruptionLevel = .active

        let request = UNNotificationRequest(
            identifier: "pingscope-test-\(UUID().uuidString)",
            content: content,
            trigger: UNTimeIntervalNotificationTrigger(timeInterval: 1, repeats: false)
        )

        do {
            try await operations.add(request)
            return true
        } catch {
            logger?("test notification delivery failed error=\(error.localizedDescription)")
            return false
        }
    }

    func hasAuthorization() async -> Bool {
        await authorizationForDelivery(waitForPendingAuthorization: true).allowed
    }

    private func authorizationForDelivery(waitForPendingAuthorization: Bool) async -> (allowed: Bool, waited: Bool) {
        // Capture before the settings await: that read may return an old
        // notDetermined value after the shared request has already completed.
        let beforeRead = authorizationState()
        let state = await permissionState()
        guard !Task.isCancelled else { return (false, false) }
        let afterRead = authorizationState()
        if Self.isAuthorized(state) {
            let overlappedRequest = beforeRead.request != nil || beforeRead.revision != afterRead.revision
            return (true, waitForPendingAuthorization && overlappedRequest)
        }
        if waitForPendingAuthorization, state == .notDetermined,
           let request = beforeRead.request ?? afterRead.request {
            do {
                _ = try await request.result.value()
            } catch {
                return (false, true)
            }
            guard !Task.isCancelled else { return (false, true) }
            let latest = await permissionState()
            guard !Task.isCancelled else { return (false, true) }
            if Self.isAuthorized(latest) { return (true, true) }
            logger?("notification delivery skipped authorization=\(latest.rawValue)")
            return (false, true)
        }
        if waitForPendingAuthorization, state == .notDetermined, beforeRead.revision != afterRead.revision {
            // An entire request may have started and finished during the
            // settings read, leaving neither snapshot with a pending task.
            let latest = await permissionState()
            return (!Task.isCancelled && Self.isAuthorized(latest), true)
        }
        logger?("notification delivery skipped authorization=\(state.rawValue)")
        return (false, false)
    }

    private static func isAuthorized(_ state: NotificationPermissionState) -> Bool {
        state == .authorized || state == .provisional
    }

    private func authorizationState() -> (request: AuthorizationRequest?, revision: UInt64) {
        centerLock.withLock { (authorizationRequest, authorizationRevision) }
    }

    private func sharedAuthorizationRequest(
        using operations: MacNotificationOperations,
        expectedRevision: UInt64
    ) -> AuthorizationRequest? {
        centerLock.withLock {
            if let authorizationRequest { return authorizationRequest }
            guard authorizationRevision == expectedRevision else { return nil }
            let request = AuthorizationRequest()
            authorizationRequest = request
            authorizationRevision &+= 1
            // This task belongs to the user-facing request. Cancelling one
            // delivery or explicit caller only cancels its own result waiter.
            Task { [weak self, logger] in
                do {
                    _ = try await operations.requestAuthorization()
                } catch {
                    logger?("notification authorization failed error=\(error.localizedDescription)")
                }
                let granted = Self.isAuthorized(await operations.permissionState())
                self?.clearAuthorizationRequest(id: request.id)
                await request.result.finish(granted)
            }
            return request
        }
    }

    private func clearAuthorizationRequest(id: UUID) {
        centerLock.withLock {
            if authorizationRequest?.id == id {
                authorizationRequest = nil
                authorizationRevision &+= 1
            }
        }
    }

    func ensureAuthorization() async -> Bool {
        switch await permissionState() {
        case .authorized, .provisional:
            return true
        case .notDetermined:
            return await requestAuthorization()
        default:
            return false
        }
    }

    private func notificationOperationsIfAvailable() -> MacNotificationOperations? {
        if let operations { return operations }
        guard let center = notificationCenterIfAvailable() else { return nil }
        return MacNotificationOperations(
            permissionState: {
                let settings = await center.notificationSettings()
                switch settings.authorizationStatus {
                case .authorized: return .authorized
                case .provisional, .ephemeral: return .provisional
                case .notDetermined: return .notDetermined
                case .denied: return .denied
                @unknown default: return .unknown
                }
            },
            requestAuthorization: { try await center.requestAuthorization(options: [.alert, .sound]) },
            add: { try await center.add($0) }
        )
    }

    private func notificationCenterIfAvailable() -> UNUserNotificationCenter? {
        centerLock.lock()
        defer { centerLock.unlock() }
        if let center {
            return center
        }

        guard let bundleIdentifier = Bundle.main.bundleIdentifier, !bundleIdentifier.isEmpty else {
            return nil
        }

        let created = UNUserNotificationCenter.current()
        created.delegate = self
        center = created
        return created
    }
}

private struct NotificationMessage {
    let title: String
    let body: String

    init(decision: AlertDecision, hosts: [HostConfig]) {
        let hostNameByID = Dictionary(uniqueKeysWithValues: hosts.map { ($0.id, $0.displayName) })
        func hostName(_ id: UUID) -> String {
            hostNameByID[id] ?? "Host"
        }

        switch decision {
        case let .hostDown(hostID):
            let name = hostName(hostID)
            title = "\(name) is down"
            body = "PingScope has reached the configured failure threshold."
        case let .recovered(hostID):
            let name = hostName(hostID)
            title = "\(name) recovered"
            body = "Latency measurements are receiving responses again."
        case let .highLatency(hostID):
            let name = hostName(hostID)
            title = "High latency on \(name)"
            body = "Latency crossed the configured notification threshold."
        case let .networkChange(previousGateway, currentGateway):
            title = "Network changed"
            body = "Gateway changed from \(previousGateway ?? "none") to \(currentGateway ?? "none")."
        case .internetLoss:
            title = "Internet connection lost"
            body = "All enabled hosts are currently failing."
        case let .networkStatus(status):
            title = status.displayName
            body = "PingScope detected a network status change."
        case .localNetworkDown:
            title = "Local network down"
            body = "PingScope thinks the router or local gateway is the failing boundary."
        case .ispPathDown:
            title = "ISP path down"
            body = "The local gateway responds, but the ISP or modem path does not."
        case .upstreamDown:
            title = "Internet path down"
            body = "Local connectivity is available, but upstream internet checks are failing."
        case let .remoteServiceDown(hostIDs):
            let names = hostIDs.prefix(3).map(hostName).joined(separator: ", ")
            let extra = hostIDs.count > 3 ? ", +\(hostIDs.count - 3) more" : ""
            title = hostIDs.count == 1 ? "\(names) is unreachable" : "Remote services unreachable"
            body = "\(names)\(extra) failed while inner network checks were reachable."
        case let .pathDegraded(tier):
            title = "\(tier.settingsName) degraded"
            body = "PingScope detected slow or unreliable responses on this part of the path."
        case .pathRecovered:
            title = "Network path recovered"
            body = "PingScope measurements are reachable again."
        }
    }
}
