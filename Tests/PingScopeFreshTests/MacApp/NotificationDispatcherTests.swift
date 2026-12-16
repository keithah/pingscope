import PingScopeCore
import UserNotifications
import XCTest
@testable import PingScope

private final class NotificationBackendProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var status: UNAuthorizationStatus
    private(set) var requestCount = 0
    private(set) var addedRequests: [UNNotificationRequest] = []

    init(status: UNAuthorizationStatus) {
        self.status = status
    }

    func setStatus(_ status: UNAuthorizationStatus) {
        lock.withLock { self.status = status }
    }

    func requestCountSnapshot() -> Int {
        lock.withLock { requestCount }
    }

    func addedSnapshot() -> [UNNotificationRequest] {
        lock.withLock { addedRequests }
    }

    func makeBackend() -> MacNotificationBackend {
        MacNotificationBackend(
            authorizationStatus: { [self] in
                lock.withLock { status }
            },
            requestAuthorization: { [self] in
                lock.withLock {
                    requestCount += 1
                    status = .authorized
                }
                return true
            },
            add: { [self] request in
                lock.withLock { addedRequests.append(request) }
            }
        )
    }
}

private final class NotificationLogProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String] = []

    func append(_ message: String) {
        lock.withLock { values.append(message) }
    }

    func messages() -> [String] {
        lock.withLock { values }
    }
}

private final class FakeNotificationDispatcher: MacNotificationDispatching, @unchecked Sendable {
    private let lock = NSLock()
    private var state: NotificationPermissionState
    private var requests = 0
    private var delivered: [AlertDecision] = []

    init(state: NotificationPermissionState) {
        self.state = state
    }

    func deliver(_ decision: AlertDecision, hosts: [HostConfig]) async {
        lock.withLock { delivered.append(decision) }
    }

    func deliver(_ decisions: [AlertDecision], hosts: [HostConfig]) async {
        lock.withLock { delivered.append(contentsOf: decisions) }
    }

    func permissionState() async -> NotificationPermissionState {
        lock.withLock { state }
    }

    func requestAuthorization() async -> Bool {
        lock.withLock {
            requests += 1
            state = .authorized
        }
        return true
    }

    func sendTestNotification() async -> Bool { true }

    func requestCount() -> Int {
        lock.withLock { requests }
    }
}

final class NotificationDispatcherTests: XCTestCase {
    private let host = HostConfig(displayName: "Test Host", address: "1.1.1.1")

    func testDeliverIsCheckOnlyForNotDeterminedAndDeniedAuthorization() async {
        for status in [UNAuthorizationStatus.notDetermined, .denied] {
            let probe = NotificationBackendProbe(status: status)
            let log = NotificationLogProbe()
            let dispatcher = MacNotificationDispatcher(logger: { log.append($0) }, backend: probe.makeBackend())

            await dispatcher.deliver(.hostDown(hostID: host.id), hosts: [host])

            XCTAssertTrue(probe.addedSnapshot().isEmpty, "status \(status.rawValue) must drop alerts")
            XCTAssertEqual(probe.requestCountSnapshot(), 0, "background delivery must never prompt")
            let messages = log.messages()
            XCTAssertTrue(
                messages.contains {
                    $0.contains("notification alert dropped")
                        && $0.contains(status == .denied ? "permission=denied" : "permission=notDetermined")
                },
                "dropped alerts must log the permission state: \(messages)"
            )
        }
    }

    func testDeliverSchedulesWithoutPromptingWhenAuthorized() async {
        let probe = NotificationBackendProbe(status: .authorized)
        let dispatcher = MacNotificationDispatcher(logger: { _ in }, backend: probe.makeBackend())

        await dispatcher.deliver(.hostDown(hostID: host.id), hosts: [host])

        XCTAssertEqual(probe.requestCountSnapshot(), 0)
        XCTAssertEqual(probe.addedSnapshot().map(\.content.title), ["Test Host is down"])
    }

    @MainActor
    func testLaunchPermissionRequestFiresOnlyWhenEnabledAndNotDetermined() async throws {
        let defaults = UITestingEnvironment.defaults
        let savedRules = defaults.notificationRules
        defer { defaults.notificationRules = savedRules }
        let suite = "NotificationDispatcherTests.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }

        defaults.notificationRules = NotificationRuleSet(isEnabled: true)
        let enabledFake = FakeNotificationDispatcher(state: .notDetermined)
        let enabledModel = PingScopeModel(
            cloudSyncDefaultsSuiteName: suite,
            notificationDispatcher: enabledFake
        )
        enabledModel.refreshNotificationPermission()
        let enabledDeadline = ContinuousClock.now.advanced(by: .seconds(1))
        while await enabledFake.requestCount() == 0, ContinuousClock.now < enabledDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        let enabledCount = await enabledFake.requestCount()
        XCTAssertEqual(enabledCount, 1, "enabled alerts with undetermined permission should prompt once at launch")

        defaults.notificationRules = NotificationRuleSet(isEnabled: false)
        let disabledFake = FakeNotificationDispatcher(state: .notDetermined)
        let disabledModel = PingScopeModel(
            cloudSyncDefaultsSuiteName: suite,
            notificationDispatcher: disabledFake
        )
        disabledModel.refreshNotificationPermission()
        let stateDeadline = ContinuousClock.now.advanced(by: .seconds(1))
        while disabledModel.notificationPermissionState != .notDetermined,
              ContinuousClock.now < stateDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(disabledModel.notificationPermissionState, .notDetermined)
        let disabledCount = await disabledFake.requestCount()
        XCTAssertEqual(disabledCount, 0, "disabled rules must not trigger the launch prompt")
    }
}
