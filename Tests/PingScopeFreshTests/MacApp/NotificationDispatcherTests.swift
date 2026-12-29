import PingScopeCore
import UserNotifications
import XCTest
@testable import PingScope

private final class NotificationBackendProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var status: NotificationPermissionState
    private(set) var requestCount = 0
    private(set) var addedRequests: [UNNotificationRequest] = []

    init(status: NotificationPermissionState) {
        self.status = status
    }

    func setStatus(_ status: NotificationPermissionState) {
        lock.withLock { self.status = status }
    }

    func requestCountSnapshot() -> Int {
        lock.withLock { requestCount }
    }

    func addedSnapshot() -> [UNNotificationRequest] {
        lock.withLock { addedRequests }
    }

    func makeBackend() -> MacNotificationOperations {
        MacNotificationOperations(
            permissionState: { [self] in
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

final class NotificationDispatcherTests: XCTestCase {
    private let host = HostConfig(displayName: "Test Host", address: "1.1.1.1")

    func testDeliverIsCheckOnlyForNotDeterminedAndDeniedAuthorization() async {
        for status in [NotificationPermissionState.notDetermined, .denied] {
            let probe = NotificationBackendProbe(status: status)
            let log = NotificationLogProbe()
            let dispatcher = MacNotificationDispatcher(logger: { log.append($0) }, operations: probe.makeBackend())

            await dispatcher.deliver(.hostDown(hostID: host.id), hosts: [host])

            XCTAssertTrue(probe.addedSnapshot().isEmpty, "status \(status.rawValue) must drop alerts")
            XCTAssertEqual(probe.requestCountSnapshot(), 0, "background delivery must never prompt")
            let messages = log.messages()
            XCTAssertTrue(
                messages.contains {
                    $0.contains("notification delivery skipped")
                        && $0.contains(status == .denied ? "authorization=denied" : "authorization=notDetermined")
                },
                "dropped alerts must log the permission state: \(messages)"
            )
        }
    }

    func testStalledAddReleasesDeliveryAndLogsTheTimeout() async {
        let probe = NotificationBackendProbe(status: .authorized)
        let log = NotificationLogProbe()
        var backend = probe.makeBackend()
        backend.add = { _ in try await Task.sleep(for: .seconds(2)) }
        let dispatcher = MacNotificationDispatcher(
            logger: { log.append($0) }, operations: backend, scheduleTimeout: .milliseconds(50)
        )
        await dispatcher.deliver(.hostDown(hostID: host.id), hosts: [host])
        let delivered = await dispatcher.deliverIfAuthorized(.hostDown(hostID: host.id), hosts: [host])
        XCTAssertFalse(delivered)
        XCTAssertEqual(log.messages().filter { $0.contains("delivery timed out") }.count, 2)
    }

    func testDeliverSchedulesWithoutPromptingWhenAuthorized() async {
        let probe = NotificationBackendProbe(status: .authorized)
        let dispatcher = MacNotificationDispatcher(logger: { _ in }, operations: probe.makeBackend())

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
        let enabledFake = NotificationBackendProbe(status: .notDetermined)
        let enabledModel = PingScopeModel(
            cloudSyncDefaultsSuiteName: suite,
            notificationDispatcher: MacNotificationDispatcher(operations: enabledFake.makeBackend())
        )
        enabledModel.refreshNotificationPermission()
        let enabledDeadline = ContinuousClock.now.advanced(by: .seconds(1))
        while enabledFake.requestCountSnapshot() == 0, ContinuousClock.now < enabledDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        let enabledCount = enabledFake.requestCountSnapshot()
        XCTAssertEqual(enabledCount, 1, "enabled alerts with undetermined permission should prompt once at launch")

        defaults.notificationRules = NotificationRuleSet(isEnabled: false)
        let disabledFake = NotificationBackendProbe(status: .notDetermined)
        let disabledModel = PingScopeModel(
            cloudSyncDefaultsSuiteName: suite,
            notificationDispatcher: MacNotificationDispatcher(operations: disabledFake.makeBackend())
        )
        disabledModel.refreshNotificationPermission()
        let stateDeadline = ContinuousClock.now.advanced(by: .seconds(1))
        while disabledModel.notificationPermissionState != .notDetermined,
              ContinuousClock.now < stateDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(disabledModel.notificationPermissionState, .notDetermined)
        let disabledCount = disabledFake.requestCountSnapshot()
        XCTAssertEqual(disabledCount, 0, "disabled rules must not trigger the launch prompt")
    }
}
