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

    var isIndeterminate: Bool {
        self == .notDetermined || self == .unknown
    }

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
    private actor AuthorizationRequest {
        private let result = AsyncFirstResult<NotificationPermissionState>()
        private var resolution: NotificationPermissionState?
        private var observer: (@Sendable (NotificationPermissionState) -> Void)?

        func wait() async throws -> NotificationPermissionState {
            if let resolution { return resolution }
            return try await result.value()
        }

        func releaseWaiters() async {
            guard resolution == nil else { return }
            await result.finish(.requesting)
        }

        func observe(_ handler: @escaping @Sendable (NotificationPermissionState) -> Void) {
            if let resolution { handler(resolution) } else { observer = handler }
        }

        func finish(_ state: NotificationPermissionState) async {
            resolution = state
            observer?(state)
            observer = nil
            await result.finish(state)
        }
    }

    private struct AuthorizationState {
        var request: AuthorizationRequest?
        var completed: AuthorizationRequest?
        var revision: UInt64 = 0

        // Only callers whose settings read overlapped the prompt may use its
        // result. Later deliveries must check permission independently.
        func overlappingRequest(since before: Self) -> AuthorizationRequest? {
            request ?? (revision != before.revision ? completed : nil)
        }
    }

    // The dispatcher's nonisolated async methods run concurrently; the lock
    // protects both the cached center and the shared user-facing request.
    private let centerLock = NSLock()
    private var center: UNUserNotificationCenter?
    private var authorization = AuthorizationState()
    private let logger: (@Sendable (String) -> Void)?
    private let operations: MacNotificationOperations?
    private let settingsTimeout: Duration
    private let requestTimeout: Duration
    private let scheduleTimeout: Duration

    init(
        logger: (@Sendable (String) -> Void)? = { DebugLog.write($0) },
        operations: MacNotificationOperations? = nil,
        settingsTimeout: Duration = .seconds(2),
        requestTimeout: Duration = .seconds(120),
        scheduleTimeout: Duration = .seconds(5)
    ) {
        self.logger = logger
        self.operations = operations
        self.settingsTimeout = settingsTimeout
        self.requestTimeout = requestTimeout
        self.scheduleTimeout = scheduleTimeout
        super.init()
    }

    func deliver(
        _ decision: AlertDecision,
        hosts: [HostConfig],
        waitForPendingAuthorization: Bool = true
    ) async {
        await deliver([decision], hosts: hosts, waitForPendingAuthorization: waitForPendingAuthorization)
    }

    @discardableResult
    func deliver(
        _ decisions: [AlertDecision],
        hosts: [HostConfig],
        waitForPendingAuthorization: Bool = true,
        validate: MacNotificationValidation? = nil
    ) async -> [AlertDecision] {
        guard !decisions.isEmpty, !Task.isCancelled else { return [] }
        // Never fire a system permission prompt from a background
        // alert path (it can appear at arbitrary moments, e.g. a fresh
        // install's first host-down seconds after launch). The launch refresh
        // prompts once when rules are enabled and permission is undetermined;
        // otherwise authorization is requested from explicit user actions
        // (settings toggle/test). An already-open request may be awaited, but
        // delivery still requires an allowed permission state after it finishes.
        let authorization = await authorizationForDelivery(waitForPendingAuthorization: waitForPendingAuthorization)
        guard authorization.allowed, !Task.isCancelled else { return [] }
        let currentDecisions = await validate?(decisions, authorization.waited) ?? decisions
        guard !Task.isCancelled else { return [] }
        guard let operations = notificationOperationsIfAvailable() else { return [] }

        return await withTaskGroup(of: AlertDecision?.self) { group in
            for decision in currentDecisions {
                guard !Task.isCancelled else { break }
                let request = Self.notificationRequest(for: decision, hosts: hosts)
                group.addTask { [self] in
                    let outcome = await addRuntimeRequest(request, using: operations, category: decision.logCategory)
                    return outcome == .delivered ? decision : nil
                }
            }
            var delivered: [AlertDecision] = []
            for await decision in group {
                if let decision { delivered.append(decision) }
            }
            return delivered
        }
    }

    private func addRuntimeRequest(
        _ request: UNNotificationRequest,
        using operations: MacNotificationOperations,
        category: String
    ) async -> PingRuntime.AlertDelivery {
        guard !Task.isCancelled else { return .suppressed }
        let outcome = await add(request, using: operations, category: category)
        // Retry a definite rejection once with the same identifier. A
        // timeout has an unknown outcome and must never be retried here.
        guard outcome == .retry, !Task.isCancelled else { return outcome }
        return await add(request, using: operations, category: category)
    }

    /// Background gateway changes must not wait for or open a consent sheet.
    func deliverIfAuthorized(_ decision: AlertDecision, hosts: [HostConfig]) async -> PingRuntime.AlertDelivery {
        let permission = await authorizationForDelivery(waitForPendingAuthorization: false)
        // A later permission grant must not announce an old network change.
        guard permission.allowed, !Task.isCancelled, let operations = notificationOperationsIfAvailable() else {
            return .suppressed
        }
        let request = Self.notificationRequest(for: decision, hosts: hosts)
        return await addRuntimeRequest(request, using: operations, category: decision.logCategory)
    }

    // A stuck notification-center reply must not pin the runtime event stream.
    // Timeout leaves delivery unconfirmed, so never resubmit the same request.
    private func add(
        _ request: UNNotificationRequest,
        using operations: MacNotificationOperations,
        category: String
    ) async -> PingRuntime.AlertDelivery {
        let result = await TimeoutRace.run(scheduleTimeout, joinTimeout: .zero) {
            try await operations.add(request)
        }
        switch result {
        case .success: return .delivered
        case .cancelled: return .unconfirmed
        case .timeout:
            logger?("notification delivery timed out category=\(category)")
            return .unconfirmed
        case let .failure(failure):
            logger?("notification delivery failed category=\(category) code=\((failure.error as NSError).code)")
        }
        return .retry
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
        return await Self.readSettings(operations, timeout: settingsTimeout)
    }

    func refreshedPermissionState() async -> NotificationPermissionState {
        let state = await permissionState()
        guard state == .unknown, !Task.isCancelled else { return state }
        return await permissionState()
    }

    private static func readSettings(
        _ operations: MacNotificationOperations, timeout: Duration
    ) async -> NotificationPermissionState {
        let result = await TimeoutRace.run(timeout, joinTimeout: .zero, operation: operations.permissionState)
        guard case let .success(state) = result else { return .unknown }
        return state
    }

    func requestAuthorization() async -> Bool {
        Self.isAuthorized(await requestAuthorizationState())
    }

    func requestAuthorizationState() async -> NotificationPermissionState {
        guard let operations = notificationOperationsIfAvailable() else { return .unavailable }
        while !Task.isCancelled {
            let beforeRead = authorizationState()
            let state = await Self.readSettings(operations, timeout: settingsTimeout)
            guard !Task.isCancelled else { return .unknown }
            guard state.isIndeterminate else { return state }
            guard let request = authorizationState().overlappingRequest(since: beforeRead) ?? sharedAuthorizationRequest(
                using: operations,
                expectedRevision: beforeRead.revision
            ) else {
                // A completed request raced this settings read. Check the
                // actual permission again before starting another request.
                continue
            }
            do {
                let result = try await request.wait()
                return Task.isCancelled ? .unknown : result
            } catch {
                return .unknown
            }
        }
        return .unknown
    }

    func sendTestNotification() async -> PingRuntime.AlertDelivery {
        guard await ensureAuthorization(), !Task.isCancelled else { return .suppressed }
        guard let operations = notificationOperationsIfAvailable() else { return .suppressed }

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

        return await add(request, using: operations, category: "test")
    }

    private func authorizationForDelivery(waitForPendingAuthorization: Bool) async -> (allowed: Bool, waited: Bool) {
        // Capture before the settings await: that read may return an old
        // notDetermined value after the shared request has already completed.
        let beforeRead = authorizationState()
        let state = await refreshedPermissionState()
        guard !Task.isCancelled else { return (false, false) }
        let afterRead = authorizationState()
        if Self.isAuthorized(state) {
            let overlappedRequest = beforeRead.request != nil || beforeRead.revision != afterRead.revision
            return (true, waitForPendingAuthorization && overlappedRequest)
        }
        if waitForPendingAuthorization, state.isIndeterminate,
           let request = afterRead.overlappingRequest(since: beforeRead) {
            guard let confirmed = try? await request.wait() else { return (false, true) }
            guard !Task.isCancelled else { return (false, true) }
            let latest = await permissionState()
            guard !Task.isCancelled else { return (false, true) }
            if Self.isAuthorized(latest) || (latest.isIndeterminate && Self.isAuthorized(confirmed)) {
                return (true, true)
            }
            logger?("notification delivery skipped authorization=\(latest.rawValue)")
            return (false, true)
        }
        logger?("notification delivery skipped authorization=\(state.rawValue)")
        return (false, false)
    }

    static func isAuthorized(_ state: NotificationPermissionState) -> Bool {
        state == .authorized || state == .provisional
    }

    private func authorizationState() -> AuthorizationState {
        centerLock.withLock { authorization }
    }

    func observePendingAuthorization(_ handler: @escaping @Sendable (NotificationPermissionState) -> Void) async {
        let snapshot = authorizationState()
        await (snapshot.request ?? snapshot.completed)?.observe(handler)
    }

    private func sharedAuthorizationRequest(
        using operations: MacNotificationOperations,
        expectedRevision: UInt64
    ) -> AuthorizationRequest? {
        centerLock.withLock {
            if let request = authorization.request { return request }
            guard authorization.revision == expectedRevision else { return nil }
            let request = AuthorizationRequest()
            authorization.request = request
            authorization.revision &+= 1
            // This task belongs to the user-facing request. Cancelling one
            // delivery or explicit caller only cancels its own result waiter.
            Task { [weak self, logger, requestTimeout, settingsTimeout] in
                // Bound the wait, not the system sheet. A late answer must still
                // reach Settings, and another caller must share the open prompt.
                let deadline = Task {
                    do { try await Task.sleep(for: requestTimeout) } catch { return }
                    await request.releaseWaiters()
                }
                defer { deadline.cancel() }
                let result: NotificationPermissionState
                do {
                    let granted = try await operations.requestAuthorization()
                    let state = await Self.readSettings(operations, timeout: settingsTimeout)
                    // A missing or stale settings reply cannot undo a confirmed
                    // grant. An explicit denial always takes precedence.
                    result = granted && state.isIndeterminate ? .authorized : state
                } catch {
                    logger?("notification authorization failed")
                    result = .unknown
                }
                self?.clearAuthorizationRequest(request)
                await request.finish(result)
            }
            return request
        }
    }

    private func clearAuthorizationRequest(_ request: AuthorizationRequest) {
        centerLock.withLock {
            if authorization.request === request {
                authorization.completed = authorization.request
                authorization.request = nil
                authorization.revision &+= 1
            }
        }
    }

    func ensureAuthorization() async -> Bool {
        switch await permissionState() {
        case .authorized, .provisional:
            return true
        case .notDetermined, .unknown:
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
        func hostName(_ id: UUID) -> String {
            hosts.first { $0.id == id }?.displayName ?? "Host"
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
