import XCTest
@testable import PingScope
import PingScopeCore
@preconcurrency import UserNotifications

@MainActor
final class MacNotificationDispatcherTests: XCTestCase {
    func testGrantAndWaitingAlertSurviveTimedOutConfirmationWithoutAuthorizingFutureAlerts() async {
        let center = NotificationOperationProbe(state: .notDetermined)
        let dispatcher = MacNotificationDispatcher(
            logger: nil, operations: center.operations, settingsTimeout: .milliseconds(100)
        )
        let request = Task { await dispatcher.requestAuthorizationState() }
        await waitUntil("prompt started") { await center.requestCount == 1 }
        let alert = Task { await dispatcher.deliver(.internetLoss, hosts: []) }
        await waitUntil("delivery checked permission") { await center.permissionReadCount >= 2 }
        let gate = await center.holdNextPermissionRead()
        await center.finishRequest(state: .unknown, returned: true)
        let status = await request.value
        await gate.finish(())
        await alert.value
        XCTAssertEqual(status, .authorized)
        await dispatcher.deliver(.internetLoss, hosts: [])
        let titles = await center.deliveredTitles
        XCTAssertEqual(titles, ["Internet connection lost"])
    }

    func testExplicitTestNotificationRetriesTimedOutReadWithoutPromptingAnAuthorizedUser() async {
        let center = NotificationOperationProbe(state: .authorized)
        let dispatcher = MacNotificationDispatcher(
            logger: nil, operations: center.operations, settingsTimeout: .milliseconds(100)
        )
        let gate = await center.holdNextPermissionRead()
        let sent = await dispatcher.sendTestNotification()
        await gate.finish(())
        let prompts = await center.requestCount
        let titles = await center.deliveredTitles
        XCTAssertEqual(sent, .delivered)
        XCTAssertEqual(prompts, 0)
        XCTAssertEqual(titles, ["PingScope Notifications"])
    }

    func testStalledSettingsReadTimesOutWithoutPromptingAndCanRecover() async {
        let center = NotificationOperationProbe(state: .authorized)
        let dispatcher = MacNotificationDispatcher(
            logger: nil, operations: center.operations, settingsTimeout: .milliseconds(100)
        )
        let gate = await center.holdNextPermissionRead()
        let finished = XCTestExpectation(description: "stalled settings released")
        let read = Task {
            let result = await dispatcher.permissionState()
            XCTAssertEqual(result, .unknown)
            finished.fulfill()
        }
        await fulfillment(of: [finished], timeout: 2)
        await gate.finish(())
        await read.value
        let recovered = await dispatcher.permissionState()
        let prompts = await center.requestCount
        XCTAssertEqual(recovered, .authorized)
        XCTAssertEqual(prompts, 0)
    }

    func testTimedOutBackgroundReadRetriesOnceWithoutPrompting() async {
        let center = NotificationOperationProbe(state: .authorized)
        let dispatcher = MacNotificationDispatcher(
            logger: nil, operations: center.operations, settingsTimeout: .milliseconds(100)
        )
        let gate = await center.holdNextPermissionRead()
        await dispatcher.deliver(.internetLoss, hosts: [])
        await gate.finish(())
        let prompts = await center.requestCount
        let reads = await center.permissionReadCount
        let titles = await center.deliveredTitles
        XCTAssertEqual(prompts, 0)
        XCTAssertEqual(reads, 2)
        XCTAssertEqual(titles, ["Internet connection lost"])
    }

    func testStalledSharedPromptReleasesDeliveryWithoutOpeningAnotherSheet() async {
        let center = NotificationOperationProbe(state: .notDetermined)
        let dispatcher = MacNotificationDispatcher(
            logger: nil, operations: center.operations, requestTimeout: .milliseconds(300)
        )
        let finished = XCTestExpectation(description: "prompt and delivery released")
        finished.expectedFulfillmentCount = 2
        let request = Task {
            let granted = await dispatcher.requestAuthorization()
            XCTAssertFalse(granted)
            finished.fulfill()
        }
        await waitUntil("first prompt started") { await center.requestCount == 1 }
        let delivery = Task {
            await dispatcher.deliver(.internetLoss, hosts: [])
            finished.fulfill()
        }
        await waitUntil("waiting delivery checked permission") { await center.permissionReadCount >= 2 }
        await fulfillment(of: [finished], timeout: 2)
        await request.value
        await delivery.value
        let titles = await center.deliveredTitles
        XCTAssertTrue(titles.isEmpty)

        let pending = await dispatcher.requestAuthorizationState()
        let promptCount = await center.requestCount
        XCTAssertEqual(pending, .requesting)
        XCTAssertEqual(promptCount, 1)
        let response = XCTestExpectation(description: "late answer reaches the observer")
        await dispatcher.observePendingAuthorization { state in
            XCTAssertEqual(state, .denied)
            response.fulfill()
        }
        await center.finishRequest(state: .denied, returned: false)
        await fulfillment(of: [response], timeout: 1)
        await center.resetPermission(to: .notDetermined)
        let retry = Task { await dispatcher.requestAuthorization() }
        await waitUntil("a new prompt can start") { await center.requestCount == 2 }
        await center.finishRequest(state: .authorized, returned: true)
        let granted = await retry.value
        XCTAssertTrue(granted)
    }

    func testModelPreservesConfirmedStatusAcrossTestNotificationAndStaleSettings() async {
        let center = NotificationOperationProbe(state: .authorized)
        let dispatcher = MacNotificationDispatcher(logger: nil, operations: center.operations)
        let suite = "tests.permission.\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let model = PingScopeModel(
            cloudSyncDefaultsSuiteName: suite,
            notificationDispatcher: dispatcher
        )
        let read = await center.holdNextPermissionRead(returnCurrentStateAfterRelease: true, skippingReads: 1)
        model.sendTestNotification()
        await waitUntil("test scheduled and refreshing settings") { await center.permissionReadCount == 2 }
        await center.resetPermission(to: .unknown)
        await read.finish(())
        await waitUntil("test confirmed the grant") { @MainActor in model.notificationPermissionState == .authorized }
        model.refreshNotificationPermission()
        await waitUntil("both stale reads returned") { await center.permissionReadCount >= 5 }
        XCTAssertEqual(model.notificationPermissionState, .authorized)
        await center.resetPermission(to: .denied)
        model.refreshNotificationPermission()
        await waitUntil("denial overrides the grant") { @MainActor in model.notificationPermissionState == .denied }
    }

    func testEnablingNotificationsRequestsPermissionFromUnknownState() async {
        let center = NotificationOperationProbe(state: .notDetermined)
        let dispatcher = MacNotificationDispatcher(logger: nil, operations: center.operations)
        let suite = "tests.permission.\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let model = PingScopeModel(cloudSyncDefaultsSuiteName: suite, notificationDispatcher: dispatcher)
        let previous = model.notificationRules
        defer { model.notificationRules = previous }
        XCTAssertEqual(model.notificationPermissionState, .unknown)
        model.setNotificationsEnabled(true)
        await waitUntil("prompt from unknown state") { await center.requestCount == 1 }
        await center.finishRequest(state: .authorized, returned: true)
        await waitUntil("permission granted") { @MainActor in model.notificationPermissionState == .authorized }
    }

    func testModelCanRecheckPermissionAfterDeadlineAndAcceptLateAnswer() async {
        let center = NotificationOperationProbe(state: .notDetermined)
        let dispatcher = MacNotificationDispatcher(
            logger: nil, operations: center.operations, requestTimeout: .milliseconds(100)
        )
        let suite = "tests.permission.\(UUID().uuidString)"
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let model = PingScopeModel(cloudSyncDefaultsSuiteName: suite, notificationDispatcher: dispatcher)
        model.requestNotificationPermission()
        await waitUntil("the permission controls are available again") { @MainActor in
            model.notificationPermissionState == .unknown && model.notificationRequestMessage != nil
        }
        model.requestNotificationPermission()
        await waitUntil("retry joined the open sheet") { @MainActor in model.notificationPermissionState == .unknown }
        let prompts = await center.requestCount
        XCTAssertEqual(prompts, 1)
        await center.finishRequest(state: .authorized, returned: true)
        await waitUntil("late answer updated Settings") { @MainActor in model.notificationPermissionState == .authorized }
    }

    func testConfirmedGrantSurvivesUndecidedSettingsForWaitingDeliveryOnly() async {
        let center = NotificationOperationProbe(state: .notDetermined)
        let dispatcher = MacNotificationDispatcher(logger: nil, operations: center.operations)
        let host = HostConfig(displayName: "Edge", address: "1.1.1.1")
        let request = Task { await dispatcher.requestAuthorization() }
        await waitUntil("explicit permission prompt") { await center.requestCount == 1 }
        let delivery = Task { await dispatcher.deliver(.hostDown(hostID: host.id), hosts: [host]) }
        await waitUntil("delivery checked the pending permission") { await center.permissionReadCount >= 2 }
        await center.finishRequest(state: .notDetermined, returned: true)
        let granted = await request.value
        await delivery.value
        XCTAssertTrue(granted)
        await dispatcher.deliver(.hostDown(hostID: host.id), hosts: [host])
        let titles = await center.deliveredTitles
        XCTAssertEqual(titles, ["Edge is down"])
    }

    func testDeliveryFailureLogsExcludeGatewaysAndErrorDetails() async {
        let logged = XCTestExpectation(description: "both runtime attempts and the test failure were logged")
        logged.expectedFulfillmentCount = 3
        let operations = MacNotificationOperations(
            permissionState: { .authorized },
            requestAuthorization: { true },
            add: { _ in throw NSError(domain: "fixture", code: 42, userInfo: [NSLocalizedDescriptionKey: "private-host"]) }
        )
        let dispatcher = MacNotificationDispatcher(
            logger: { message in
                XCTAssertFalse(message.contains("192.168."))
                XCTAssertFalse(message.contains("private-host"))
                logged.fulfill()
            },
            operations: operations
        )
        await dispatcher.deliver(.networkChange(previousGateway: "192.168.1.1", currentGateway: "192.168.2.1"), hosts: [])
        let sent = await dispatcher.sendTestNotification()
        XCTAssertEqual(sent, .retry)
        await fulfillment(of: [logged], timeout: 1)
    }

    func testDuplicateHostIDsInNotificationInputKeepFirstName() async {
        let center = NotificationOperationProbe(state: .authorized)
        let dispatcher = MacNotificationDispatcher(logger: nil, operations: center.operations)
        let host = HostConfig(displayName: "Edge", address: "1.1.1.1")
        var duplicate = host
        duplicate.displayName = "Duplicate"
        await dispatcher.deliver(.hostDown(hostID: host.id), hosts: [host, duplicate])
        let titles = await center.deliveredTitles
        XCTAssertEqual(titles, ["Edge is down"])
    }

    func testHostDownWaitsForAnAlreadyRequestedPermissionAndDeliversAfterGrant() async {
        let center = NotificationOperationProbe(state: .notDetermined)
        let dispatcher = MacNotificationDispatcher(logger: nil, operations: center.operations)
        let host = HostConfig(displayName: "Edge", address: "1.1.1.1")
        let requestFinished = XCTestExpectation(description: "explicit permission request finished")
        let request = Task {
            _ = await dispatcher.requestAuthorization()
            requestFinished.fulfill()
        }
        await waitUntil("explicit permission request started") { await center.requestCount == 1 }

        let deliveryFinished = XCTestExpectation(description: "host-down delivery finished")
        let delivery = Task {
            await dispatcher.deliver(.hostDown(hostID: host.id), hosts: [host])
            deliveryFinished.fulfill()
        }
        await waitUntil("delivery checked the still-undetermined permission") { await center.permissionReadCount >= 2 }
        let beforeGrant = await center.deliveredTitles
        XCTAssertTrue(beforeGrant.isEmpty, "An open prompt is not permission to deliver.")

        await center.finishRequest(state: .authorized, returned: true)
        await fulfillment(of: [requestFinished, deliveryFinished], timeout: 1)
        request.cancel()
        delivery.cancel()
        let deliveredTitles = await center.deliveredTitles
        let requestCount = await center.requestCount
        XCTAssertEqual(deliveredTitles, ["Edge is down"], "The outage must not disappear while the existing prompt is open.")
        XCTAssertEqual(requestCount, 1)
    }

    func testBackgroundDeliveryWithoutAnActiveRequestNeverPrompts() async {
        for state in [NotificationPermissionState.notDetermined, .denied] {
            let center = NotificationOperationProbe(state: state)
            let dispatcher = MacNotificationDispatcher(logger: nil, operations: center.operations)
            let host = HostConfig(displayName: "Edge", address: "1.1.1.1")

            await dispatcher.deliver(.hostDown(hostID: host.id), hosts: [host])

            let requestCount = await center.requestCount
            let deliveredTitles = await center.deliveredTitles
            XCTAssertEqual(requestCount, 0, "Background delivery must not initiate permission for \(state).")
            XCTAssertTrue(deliveredTitles.isEmpty)
        }
    }

    func testExistingAuthorizedAndProvisionalPermissionDeliverWithoutRequesting() async {
        for state in [NotificationPermissionState.authorized, .provisional] {
            let center = NotificationOperationProbe(state: state)
            let dispatcher = MacNotificationDispatcher(logger: nil, operations: center.operations)
            let host = HostConfig(displayName: "Edge", address: "1.1.1.1")

            await dispatcher.deliver(.hostDown(hostID: host.id), hosts: [host])

            let requestCount = await center.requestCount
            let deliveredTitles = await center.deliveredTitles
            XCTAssertEqual(requestCount, 0)
            XCTAssertEqual(deliveredTitles, ["Edge is down"])
        }
    }

    func testConcurrentExplicitRequestsShareThePromptAndCompletionAllowsANewRequest() async {
        let center = NotificationOperationProbe(state: .notDetermined)
        let dispatcher = MacNotificationDispatcher(logger: nil, operations: center.operations)
        let firstFinished = XCTestExpectation(description: "first request finished")
        let first = Task {
            _ = await dispatcher.requestAuthorization()
            firstFinished.fulfill()
        }
        await waitUntil("first prompt started") { await center.requestCount == 1 }

        // The second caller captures the active request before its settings
        // read. Hold that read until the first request has actually completed.
        let readGate = await center.holdNextPermissionRead()
        let secondFinished = XCTestExpectation(description: "second request finished")
        let second = Task {
            _ = await dispatcher.requestAuthorization()
            secondFinished.fulfill()
        }
        await waitUntil("second caller entered its permission read") { await center.permissionReadCount >= 2 }
        await center.finishRequest(state: .authorized, returned: true)
        await fulfillment(of: [firstFinished], timeout: 1)
        await readGate.finish(())
        await fulfillment(of: [secondFinished], timeout: 1)
        first.cancel()
        second.cancel()
        let coalescedCount = await center.requestCount
        XCTAssertEqual(coalescedCount, 1)

        await center.resetPermission(to: .notDetermined)
        let thirdFinished = XCTestExpectation(description: "new permission request finished")
        let third = Task {
            _ = await dispatcher.requestAuthorization()
            thirdFinished.fulfill()
        }
        await waitUntil("completed prompt was cleared") { await center.requestCount == 2 }
        await center.finishRequest(state: .denied, returned: false)
        await fulfillment(of: [thirdFinished], timeout: 1)
        third.cancel()
    }

    func testStalePermissionReadDetectsARequestThatStartedAndFinishedDuringTheRead() async {
        let center = NotificationOperationProbe(state: .notDetermined)
        let dispatcher = MacNotificationDispatcher(logger: nil, operations: center.operations)
        let host = HostConfig(displayName: "Edge", address: "1.1.1.1")
        let readGate = await center.holdNextPermissionRead()
        let deliveryFinished = XCTestExpectation(description: "delivery with stale settings finished")
        let delivery = Task {
            await dispatcher.deliver(.hostDown(hostID: host.id), hosts: [host])
            deliveryFinished.fulfill()
        }
        await waitUntil("background read began before any request") { await center.permissionReadCount == 1 }

        let requestFinished = XCTestExpectation(description: "intervening request finished")
        let request = Task {
            _ = await dispatcher.requestAuthorization()
            requestFinished.fulfill()
        }
        await waitUntil("intervening prompt started") { await center.requestCount == 1 }
        await center.finishRequest(state: .authorized, returned: true)
        await fulfillment(of: [requestFinished], timeout: 1)
        await readGate.finish(())
        await fulfillment(of: [deliveryFinished], timeout: 1)
        request.cancel()
        delivery.cancel()
        let deliveredTitles = await center.deliveredTitles
        XCTAssertEqual(deliveredTitles, ["Edge is down"])
    }

    func testCancellingOneDeliveryDoesNotCancelThePromptOrAnotherDelivery() async {
        let center = NotificationOperationProbe(state: .notDetermined)
        let dispatcher = MacNotificationDispatcher(logger: nil, operations: center.operations)
        let host = HostConfig(displayName: "Edge", address: "1.1.1.1")
        let requestFinished = XCTestExpectation(description: "prompt completed after cancelled delivery")
        let request = Task {
            _ = await dispatcher.requestAuthorization()
            requestFinished.fulfill()
        }
        await waitUntil("prompt started") { await center.requestCount == 1 }
        let cancelledFinished = XCTestExpectation(description: "cancelled delivery returned before grant")
        let cancelled = Task {
            await dispatcher.deliver(.hostDown(hostID: host.id), hosts: [host])
            cancelledFinished.fulfill()
        }
        await waitUntil("cancelled delivery observed the prompt") { await center.permissionReadCount >= 2 }
        cancelled.cancel()
        await fulfillment(of: [cancelledFinished], timeout: 1)
        let cancelledRequestCount = await center.cancelledRequestCount
        XCTAssertEqual(cancelledRequestCount, 0)

        let survivingFinished = XCTestExpectation(description: "surviving delivery completed")
        let surviving = Task {
            await dispatcher.deliver(.hostDown(hostID: host.id), hosts: [host])
            survivingFinished.fulfill()
        }
        await waitUntil("surviving delivery observed the prompt") { await center.permissionReadCount >= 3 }
        await center.finishRequest(state: .authorized, returned: true)
        await fulfillment(of: [requestFinished, survivingFinished], timeout: 1)
        request.cancel()
        surviving.cancel()
        let deliveredTitles = await center.deliveredTitles
        XCTAssertEqual(deliveredTitles, ["Edge is down"])
    }

    func testRequestBooleanAndErrorsDoNotOverrideActualDeniedOrUndeterminedPermission() async {
        for requestThrows in [false, true] {
            let center = NotificationOperationProbe(state: .notDetermined)
            let dispatcher = MacNotificationDispatcher(logger: nil, operations: center.operations)
            let host = HostConfig(displayName: "Edge", address: "1.1.1.1")
            let requestFinished = XCTestExpectation(description: "unsuccessful prompt finished")
            let request = Task {
                let granted = await dispatcher.requestAuthorization()
                XCTAssertFalse(granted)
                requestFinished.fulfill()
            }
            await waitUntil("prompt started") { await center.requestCount == 1 }
            let deliveryFinished = XCTestExpectation(description: "unauthorized delivery finished")
            let delivery = Task {
                await dispatcher.deliver(.hostDown(hostID: host.id), hosts: [host])
                deliveryFinished.fulfill()
            }
            await waitUntil("delivery observed the prompt") { await center.permissionReadCount >= 2 }
            await center.finishRequest(
                state: requestThrows ? .notDetermined : .denied,
                returned: true,
                throwsError: requestThrows
            )
            await fulfillment(of: [requestFinished, deliveryFinished], timeout: 1)
            request.cancel()
            delivery.cancel()
            let deliveredTitles = await center.deliveredTitles
            XCTAssertTrue(deliveredTitles.isEmpty)
        }
    }

    func testUnknownPermissionStillAllowsAnExplicitRequestButNeverABackgroundPrompt() async {
        let center = NotificationOperationProbe(state: .unknown)
        let dispatcher = MacNotificationDispatcher(logger: nil, operations: center.operations)
        let host = HostConfig(displayName: "Edge", address: "1.1.1.1")
        await dispatcher.deliver(.hostDown(hostID: host.id), hosts: [host])
        let backgroundRequestCount = await center.requestCount
        XCTAssertEqual(backgroundRequestCount, 0)

        let requestFinished = XCTestExpectation(description: "explicit unknown permission request finished")
        let request = Task {
            let granted = await dispatcher.requestAuthorization()
            XCTAssertTrue(granted)
            requestFinished.fulfill()
        }
        await waitUntil("explicit unknown permission request started") { await center.requestCount == 1 }
        await center.finishRequest(state: .authorized, returned: true)
        await fulfillment(of: [requestFinished], timeout: 1)
        request.cancel()
    }

    func testInformationalCheckOnlyDeliveryDoesNotWaitForAnOpenPrompt() async {
        let center = NotificationOperationProbe(state: .notDetermined)
        let dispatcher = MacNotificationDispatcher(logger: nil, operations: center.operations)
        let requestFinished = XCTestExpectation(description: "explicit request finished")
        let request = Task {
            _ = await dispatcher.requestAuthorization()
            requestFinished.fulfill()
        }
        await waitUntil("explicit prompt started") { await center.requestCount == 1 }
        let deliveryFinished = XCTestExpectation(description: "informational delivery skipped before grant")
        let delivery = Task {
            await dispatcher.deliver(.networkStatus(.connected), hosts: [], waitForPendingAuthorization: false)
            deliveryFinished.fulfill()
        }
        await fulfillment(of: [deliveryFinished], timeout: 1)
        await center.finishRequest(state: .authorized, returned: true)
        await fulfillment(of: [requestFinished], timeout: 1)
        request.cancel()
        delivery.cancel()
        let deliveredTitles = await center.deliveredTitles
        XCTAssertTrue(deliveredTitles.isEmpty)
    }

    func testModelStreamDeliversAnOngoingHostDownAfterGrant() async throws {
        try await checkModelHostDownAfterPermissionChange(.unchanged)
    }

    func testModelStreamSuppressesHostDownAfterRecoveryWhilePermissionIsPending() async throws {
        try await checkModelHostDownAfterPermissionChange(.recovered)
    }

    func testModelStreamSuppressesHostDownAfterDisableWhilePermissionIsPending() async throws {
        try await checkModelHostDownAfterPermissionChange(.disabled)
    }

    func testModelStreamSuppressesHostDownAfterMuteWhilePermissionIsPending() async throws {
        try await checkModelHostDownAfterPermissionChange(.muted)
    }

    func testModelStreamSuppressesHostDownAfterDeletionWhilePermissionIsPending() async throws {
        try await checkModelHostDownAfterPermissionChange(.deleted)
    }

    func testModelStreamSuppressesHostDownAfterRulesDisableWhilePermissionIsPending() async throws {
        try await checkModelHostDownAfterPermissionChange(.rulesDisabled)
    }

    func testModelStreamSuppressesHostDownAfterTypeDisableWhilePermissionIsPending() async throws {
        try await checkModelHostDownAfterPermissionChange(.typeDisabled)
    }

    func testModelStreamSuppressesTheRecoveryPairedWithAnUndeliveredDelayedDown() async throws {
        let finished = XCTestExpectation(description: "both runtime alert decisions completed")
        finished.expectedFulfillmentCount = 2
        let fixture = try NotificationModelFixture(alertTypes: [.hostDown, .recovered], didDeliver: { finished.fulfill() })
        let requestFinished = XCTestExpectation(description: "prompt finished")
        let request = Task {
            _ = await fixture.dispatcher.requestAuthorization()
            requestFinished.fulfill()
        }
        await waitUntil("prompt started") { await fixture.center.requestCount == 1 }
        fixture.model?.startRuntimeSubscriptions()
        await fixture.ingestDown()
        await waitUntil("down reached the dispatcher while permission was pending") { await fixture.center.permissionReadCount >= 2 }
        await fixture.ingestRecovery()
        await fixture.center.finishRequest(state: .authorized, returned: true)
        await fulfillment(of: [requestFinished, finished], timeout: 2)
        request.cancel()
        let deliveredTitles = await fixture.center.deliveredTitles
        XCTAssertTrue(deliveredTitles.isEmpty, "Discarding the stale down must also discard its queued recovery.")
        await fixture.close()
    }

    func testModelRevalidatesWhenAnActivePromptCompletesDuringItsPermissionRead() async throws {
        let deliveryFinished = XCTestExpectation(description: "delivery after the held permission read finished")
        let fixture = try NotificationModelFixture(didDeliver: { deliveryFinished.fulfill() })
        let requestFinished = XCTestExpectation(description: "prompt finished during the settings read")
        let request = Task {
            _ = await fixture.dispatcher.requestAuthorization()
            requestFinished.fulfill()
        }
        await waitUntil("prompt started") { await fixture.center.requestCount == 1 }
        let readGate = await fixture.center.holdNextPermissionRead(returnCurrentStateAfterRelease: true)
        fixture.model?.startRuntimeSubscriptions()
        await fixture.ingestDown()
        await waitUntil("delivery entered its held settings read") { await fixture.center.permissionReadCount >= 2 }
        await fixture.ingestRecovery()
        await fixture.center.finishRequest(state: .authorized, returned: true)
        await fulfillment(of: [requestFinished], timeout: 1)
        await readGate.finish(())
        await fulfillment(of: [deliveryFinished], timeout: 1)
        request.cancel()
        let deliveredTitles = await fixture.center.deliveredTitles
        XCTAssertTrue(deliveredTitles.isEmpty, "An allowed settings result must not hide the permission delay and stale host-down.")
        await fixture.close()
    }

    func testModelCanBeReleasedWhileItsAlertWaitsForPermission() async throws {
        let deliveryFinished = XCTestExpectation(description: "released model abandoned its pending delivery")
        let fixture = try NotificationModelFixture(didDeliver: { deliveryFinished.fulfill() })
        let requestFinished = XCTestExpectation(description: "independent user prompt finished")
        let request = Task {
            _ = await fixture.dispatcher.requestAuthorization()
            requestFinished.fulfill()
        }
        await waitUntil("prompt started") { await fixture.center.requestCount == 1 }
        fixture.model?.startRuntimeSubscriptions()
        await fixture.ingestDown()
        await waitUntil("model alert reached the pending prompt") { await fixture.center.permissionReadCount >= 2 }
        weak var weakModel: PingScopeModel?
        weakModel = fixture.model
        fixture.model = nil
        for _ in 0..<100 where weakModel != nil { await Task.yield() }
        XCTAssertNil(weakModel, "Awaiting permission must not retain the model through its subscription task.")
        await fulfillment(of: [deliveryFinished], timeout: 1)
        await fixture.center.finishRequest(state: .authorized, returned: true)
        await fulfillment(of: [requestFinished], timeout: 1)
        request.cancel()
        let deliveredTitles = await fixture.center.deliveredTitles
        XCTAssertTrue(deliveredTitles.isEmpty, "A released model must not deliver after the user eventually grants permission.")
        await fixture.close()
    }

    func testModelRevalidatesQueuedAlertsForOtherHostsAfterPermissionWait() async throws {
        let finished = XCTestExpectation(description: "all queued host transitions completed")
        finished.expectedFulfillmentCount = 4
        let fixture = try NotificationModelFixture(
            alertTypes: [.hostDown, .recovered],
            hasSecondHost: true,
            didDeliver: { finished.fulfill() }
        )
        let peer = try XCTUnwrap(fixture.peer)
        let requestFinished = XCTestExpectation(description: "prompt finished")
        let request = Task {
            _ = await fixture.dispatcher.requestAuthorization()
            requestFinished.fulfill()
        }
        await waitUntil("prompt started") { await fixture.center.requestCount == 1 }
        fixture.model?.startRuntimeSubscriptions()
        await fixture.ingestDown()
        await waitUntil("first host is waiting for permission") { await fixture.center.permissionReadCount >= 2 }
        await fixture.runtime.ingest(.failure(hostID: peer.id, reason: .timeout, timestamp: Date(timeIntervalSince1970: 100)))
        await fixture.ingestRecovery()
        await fixture.runtime.ingest(.success(hostID: peer.id, latency: .milliseconds(10), timestamp: Date(timeIntervalSince1970: 101)))
        await fixture.center.finishRequest(state: .authorized, returned: true)
        await fulfillment(of: [requestFinished, finished], timeout: 2)
        request.cancel()
        let deliveredTitles = await fixture.center.deliveredTitles
        XCTAssertTrue(deliveredTitles.isEmpty, "Queued hosts must not replay resolved down/recovery cycles after the prompt.")
        await fixture.close()
    }

    func testModelDeliversOneOngoingDownAfterARepeatedCycleDuringPermissionAndPreservesLaterRecovery() async throws {
        let completions = NotificationCompletionCounter()
        let fixture = try NotificationModelFixture(
            alertTypes: [.hostDown, .recovered],
            didDeliver: { Task { await completions.record() } }
        )
        let requestFinished = XCTestExpectation(description: "prompt finished")
        let request = Task {
            _ = await fixture.dispatcher.requestAuthorization()
            requestFinished.fulfill()
        }
        await waitUntil("prompt started") { await fixture.center.requestCount == 1 }
        fixture.model?.startRuntimeSubscriptions()
        await fixture.ingestDown()
        await waitUntil("first down is waiting for permission") { await fixture.center.permissionReadCount >= 2 }
        await fixture.ingestRecovery()
        await fixture.runtime.ingest(.failure(hostID: fixture.host.id, reason: .timeout, timestamp: Date(timeIntervalSince1970: 102)))
        await fixture.center.finishRequest(state: .authorized, returned: true)
        await fulfillment(of: [requestFinished], timeout: 1)
        await waitUntil("all permission-backlog transitions finished") { await completions.count == 3 }
        let backlogTitles = await fixture.center.deliveredTitles
        XCTAssertEqual(backlogTitles, ["Edge is down"], "One host's pre-grant cycles must yield only its ongoing down notification.")

        await fixture.runtime.ingest(.success(hostID: fixture.host.id, latency: .milliseconds(10), timestamp: Date(timeIntervalSince1970: 103)))
        await waitUntil("ordinary recovery finished") { await completions.count == 4 }
        request.cancel()
        let deliveredTitles = await fixture.center.deliveredTitles
        XCTAssertEqual(deliveredTitles, ["Edge is down", "Edge recovered"], "Skipping a duplicate down must not suppress the later ordinary recovery.")
        await fixture.close()
    }

    func testModelPreservesRecoveryWhenADuplicateBufferedDownBecomesStaleAfterAnAdmittedDown() async throws {
        let completions = NotificationCompletionCounter()
        let fixture = try NotificationModelFixture(
            alertTypes: [.hostDown, .recovered],
            didDeliver: { Task { await completions.record() } }
        )
        let requestFinished = XCTestExpectation(description: "prompt finished")
        let request = Task {
            _ = await fixture.dispatcher.requestAuthorization()
            requestFinished.fulfill()
        }
        await waitUntil("prompt started") { await fixture.center.requestCount == 1 }
        fixture.model?.startRuntimeSubscriptions()
        await fixture.ingestDown()
        await waitUntil("first down is waiting for permission") { await fixture.center.permissionReadCount >= 2 }
        await fixture.ingestRecovery()
        await fixture.runtime.ingest(.failure(hostID: fixture.host.id, reason: .timeout, timestamp: Date(timeIntervalSince1970: 102)))
        let previousReads = await fixture.center.permissionReadCount
        // Let the request owner, waiting down, and buffered recovery read
        // permission, then hold the second buffered down before validation.
        let readGate = await fixture.center.holdNextPermissionRead(skippingReads: 3)
        await fixture.center.finishRequest(state: .authorized, returned: true)
        await fulfillment(of: [requestFinished], timeout: 1)
        await waitUntil("second buffered down reached its settings read") { await fixture.center.permissionReadCount == previousReads + 4 }
        await waitUntil("first down and stale recovery finished") { await completions.count == 2 }
        let beforeRecoveryTitles = await fixture.center.deliveredTitles
        XCTAssertEqual(beforeRecoveryTitles, ["Edge is down"])

        await fixture.runtime.ingest(.success(hostID: fixture.host.id, latency: .milliseconds(10), timestamp: Date(timeIntervalSince1970: 103)))
        await readGate.finish(())
        await waitUntil("buffered down and ordinary recovery finished") { await completions.count == 4 }
        request.cancel()
        let deliveredTitles = await fixture.center.deliveredTitles
        XCTAssertEqual(deliveredTitles, ["Edge is down", "Edge recovered"], "A stale duplicate down must not suppress recovery for the down already admitted during the permission backlog.")
        await fixture.close()
    }

    func testModelPreservesOrdinaryTransitionsPublishedAfterThePermissionBacklog() async throws {
        let completions = NotificationCompletionCounter()
        let fixture = try NotificationModelFixture(
            alertTypes: [.hostDown, .recovered],
            hasSecondHost: true,
            didDeliver: { Task { await completions.record() } }
        )
        let peer = try XCTUnwrap(fixture.peer)
        let requestFinished = XCTestExpectation(description: "prompt finished")
        let request = Task {
            _ = await fixture.dispatcher.requestAuthorization()
            requestFinished.fulfill()
        }
        await waitUntil("prompt started") { await fixture.center.requestCount == 1 }
        fixture.model?.startRuntimeSubscriptions()
        await fixture.ingestDown()
        await waitUntil("first host is waiting for permission") { await fixture.center.permissionReadCount >= 2 }
        await fixture.center.finishRequest(state: .authorized, returned: true)
        await fulfillment(of: [requestFinished], timeout: 1)
        await waitUntil("permission backlog finished") { await completions.count == 1 }
        let previousReads = await fixture.center.permissionReadCount
        let readGate = await fixture.center.holdNextPermissionRead()
        await fixture.runtime.ingest(.failure(hostID: peer.id, reason: .timeout, timestamp: Date(timeIntervalSince1970: 102)))
        await waitUntil("ordinary authorized delivery reached its settings read") { await fixture.center.permissionReadCount > previousReads }
        await fixture.runtime.ingest(.success(hostID: peer.id, latency: .milliseconds(10), timestamp: Date(timeIntervalSince1970: 103)))
        await readGate.finish(())
        await waitUntil("later ordinary transitions finished") { await completions.count == 3 }
        request.cancel()
        let deliveredTitles = await fixture.center.deliveredTitles
        XCTAssertEqual(deliveredTitles, ["Edge is down", "Peer is down", "Peer recovered"])
        await fixture.close()
    }

    func testModelBroadOutageRemainsCheckOnlyDuringAnOpenPermissionPrompt() async throws {
        let completions = NotificationCompletionCounter()
        let fixture = try NotificationModelFixture(
            alertTypes: [.internetLoss],
            hasSecondHost: true,
            didDeliver: { Task { await completions.record() } }
        )
        let peer = try XCTUnwrap(fixture.peer)
        let requestFinished = XCTestExpectation(description: "prompt finished")
        let request = Task {
            _ = await fixture.dispatcher.requestAuthorization()
            requestFinished.fulfill()
        }
        await waitUntil("prompt started") { await fixture.center.requestCount == 1 }
        fixture.model?.startRuntimeSubscriptions()
        await fixture.ingestDown()
        await fixture.runtime.ingest(.failure(hostID: peer.id, reason: .timeout, timestamp: Date(timeIntervalSince1970: 100)))
        await waitUntil("broad outage was checked and skipped before permission grant") { await completions.count == 1 }
        await fixture.center.finishRequest(state: .authorized, returned: true)
        await fulfillment(of: [requestFinished], timeout: 1)
        await waitUntil("broad delivery completed for cleanup") { await completions.count == 1 }
        request.cancel()
        let deliveredTitles = await fixture.center.deliveredTitles
        XCTAssertTrue(deliveredTitles.isEmpty)
        await fixture.close()
    }

    func testOngoingOutageBufferedBehindHostPermissionGetsMatchingRecovery() async throws {
        let completions = NotificationCompletionCounter()
        let fixture = try NotificationModelFixture(
            alertTypes: [.hostDown, .recovered], hasSecondHost: true,
            didDeliver: { Task { await completions.record() } }
        )
        let peer = try XCTUnwrap(fixture.peer)
        let prompt = Task { await fixture.dispatcher.requestAuthorization() }
        defer { prompt.cancel() }
        await waitUntil("prompt started") { await fixture.center.requestCount == 1 }
        fixture.model?.startRuntimeSubscriptions()
        await fixture.ingestDown()
        await waitUntil("waiting for permission") { await fixture.center.permissionReadCount >= 2 }
        fixture.model?.notificationRules.alertTypes.insert(.internetLoss)
        await fixture.model?.notificationRulesTask?.value
        await fixture.runtime.ingest(.failure(hostID: peer.id, reason: .timeout))
        await fixture.center.finishRequest(state: .authorized, returned: true)
        _ = await prompt.value
        await waitUntil("backlog drained") { await completions.count == 2 }
        await fixture.ingestRecovery()
        await fixture.runtime.ingest(.success(hostID: peer.id, latency: .milliseconds(10)))
        await waitUntil("recovered") { await completions.count == 3 }
        let titles = await fixture.center.deliveredTitles
        XCTAssertEqual(titles.suffix(2), ["Internet connection lost", "Network path recovered"])
        await fixture.close()
    }

    func testBufferedDiagnosesRequireCurrentMatchAndEnabledType() {
        let id = UUID()
        let cases: [(NetworkPerspectiveDiagnosis.Verdict, AlertDecision, AlertType)] = [
            (.remoteServiceDown(hostIDs: [id]), .remoteServiceDown(hostIDs: [id]), .remoteServiceDown),
            (.localNetworkDown, .localNetworkDown, .localNetworkDown),
            (.ispPathDown, .ispPathDown, .ispPathDown),
            (.upstreamDown, .upstreamDown, .upstreamDown),
            (.partialDegradation(tier: .upstream), .pathDegraded(tier: .upstream), .pathDegraded)
        ]
        for (verdict, alert, type) in cases {
            var diagnosis = NetworkPerspectiveDiagnosis(scope: .upstream, title: "", detail: "", verdict: verdict)
            let rules = NotificationRuleSet(alertTypes: [type])
            XCTAssertTrue(PingScopeModel.diagnosisStillApplies(alert, diagnosis: diagnosis, rules: rules))
            XCTAssertFalse(PingScopeModel.diagnosisStillApplies(
                alert, diagnosis: diagnosis, rules: NotificationRuleSet(alertTypes: [])
            ))
            diagnosis.verdict = .allReachable
            XCTAssertFalse(PingScopeModel.diagnosisStillApplies(alert, diagnosis: diagnosis, rules: rules))
        }
    }

    func testUnconfirmedSecondDiagnosisPreservesFirstAcceptanceAndLateReceiptsStayScoped() {
        let tracker = MacOutageReceipts()
        let first = tracker.begin(RuntimeAlertEvent(decisions: [.internetLoss], hosts: []))
        XCTAssertNil(tracker.accept(.internetLoss, tickets: first))
        _ = tracker.begin(RuntimeAlertEvent(decisions: [.upstreamDown], hosts: []))
        XCTAssertTrue(tracker.admit(.pathRecovered, recoveryOnly: false))
        let second = tracker.begin(RuntimeAlertEvent(decisions: [.internetLoss], hosts: []))
        XCTAssertFalse(tracker.admit(.pathRecovered, recoveryOnly: false))
        XCTAssertNil(tracker.accept(.internetLoss, tickets: first))
        XCTAssertEqual(tracker.accept(.internetLoss, tickets: second), .pathRecovered)
        _ = tracker.begin(RuntimeAlertEvent(decisions: [.internetLoss], hosts: []))
        XCTAssertFalse(tracker.consumeDeferred(.pathRecovered, tickets: second))
        XCTAssertFalse(tracker.admit(.pathRecovered, recoveryOnly: false))
    }

    func testPathConfirmationEndsAtSilentRecoveryEvenWhenNextOutageLooksIdentical() {
        let tracker = MacOutageReceipts()
        let id = UUID()
        let first = tracker.begin(RuntimeAlertEvent(decisions: [.internetLoss], hosts: [], pathOutageID: id))
        XCTAssertNil(tracker.accept(.internetLoss, tickets: first))
        let update = tracker.begin(RuntimeAlertEvent(decisions: [.ispPathDown], hosts: [], pathOutageID: id))
        XCTAssertEqual(first, update)
        let next = tracker.begin(RuntimeAlertEvent(decisions: [.internetLoss], hosts: [], pathOutageID: UUID()))
        XCTAssertNotEqual(first, next)
        XCTAssertFalse(tracker.admit(.pathRecovered, recoveryOnly: false))
        XCTAssertNil(tracker.accept(.internetLoss, tickets: first))
        XCTAssertEqual(tracker.accept(.internetLoss, tickets: next), .pathRecovered)
    }

    func testUnpublishedHostRecoveryCannotCarryAcceptanceIntoNextOutage() {
        let tracker = MacOutageReceipts()
        let host = HostConfig.defaultInternet
        let down = AlertDecision.hostDown(hostID: host.id)
        let up = AlertDecision.recovered(hostID: host.id)
        let event = RuntimeAlertEvent(decisions: [down], hosts: [host])
        let first = tracker.begin(event)
        XCTAssertNil(tracker.accept(down, tickets: first))
        // The core can omit recovery during cooldown or an aggregate outage.
        let second = tracker.begin(event)
        XCTAssertFalse(tracker.admit(up, recoveryOnly: false))
        XCTAssertNil(tracker.accept(down, tickets: first))
        XCTAssertEqual(tracker.accept(down, tickets: second), up)
    }

    func testRetargetedHostDoesNotInheritReceiptAndRecoveryOnlyRulesWork() {
        let tracker = MacOutageReceipts()
        var host = HostConfig.defaultInternet
        let down = AlertDecision.hostDown(hostID: host.id)
        let up = AlertDecision.recovered(hostID: host.id)
        let tickets = tracker.begin(RuntimeAlertEvent(decisions: [down], hosts: [host]))
        XCTAssertNil(tracker.accept(down, tickets: tickets))
        host.address = "other.example"
        _ = tracker.begin(RuntimeAlertEvent(decisions: [up], hosts: [host]))
        XCTAssertFalse(tracker.admit(up, recoveryOnly: false))
        XCTAssertTrue(tracker.admit(up, recoveryOnly: true))
    }

    func testSwitchToRecoveryOnlyAfterDeniedOutageUsesCurrentRules() async throws {
        let completions = NotificationCompletionCounter()
        let fixture = try NotificationModelFixture(
            alertTypes: [.hostDown, .recovered],
            didDeliver: { Task { await completions.record() } }
        )
        await fixture.center.resetPermission(to: .denied)
        fixture.model?.startRuntimeSubscriptions()
        await fixture.ingestDown()
        await waitUntil("host alert checked") { await completions.count == 1 }
        fixture.model?.notificationRules.alertTypes.remove(.hostDown)
        await fixture.model?.notificationRulesTask?.value
        await fixture.center.resetPermission(to: .authorized)
        await fixture.ingestRecovery()
        await waitUntil("host recovery checked") { await completions.count == 2 }
        let titles = await fixture.center.deliveredTitles
        XCTAssertEqual(titles.count, 1)
        XCTAssertTrue(titles.first?.hasSuffix(" recovered") == true)
        await fixture.close()
    }

    func testDeniedHostDownDoesNotAnnounceRecoveryAfterLaterGrant() async throws {
        let completions = NotificationCompletionCounter()
        let fixture = try NotificationModelFixture(
            alertTypes: [.hostDown, .recovered],
            didDeliver: { Task { await completions.record() } }
        )
        await fixture.center.resetPermission(to: .denied)
        fixture.model?.startRuntimeSubscriptions()
        await fixture.ingestDown()
        await waitUntil("host alert checked") { await completions.count == 1 }
        await fixture.center.resetPermission(to: .authorized)
        await fixture.ingestRecovery()
        await waitUntil("host recovery checked") { await completions.count == 2 }
        let titles = await fixture.center.deliveredTitles
        XCTAssertTrue(titles.isEmpty)
        await fixture.close()
    }

    func testLateOutageAcceptanceStillPairsRecoveryBeforeOrAfterReceipt() async throws {
        for recoverFirst in [false, true] {
            let completions = NotificationCompletionCounter()
            let fixture = try NotificationModelFixture(
                alertTypes: [.internetLoss, .recovered], hasSecondHost: true, scheduleTimeout: .milliseconds(50),
                didDeliver: { Task { await completions.record() } }
            )
            let peer = try XCTUnwrap(fixture.peer)
            await fixture.center.resetPermission(to: .authorized)
            await fixture.center.holdNextAdd()
            fixture.model?.startRuntimeSubscriptions()
            await fixture.ingestDown()
            await fixture.runtime.ingest(.failure(hostID: peer.id, reason: .timeout))
            await waitUntil("delivery wait is bounded") { await completions.count == 1 }
            if !recoverFirst {
                await fixture.center.releaseAdd()
                await waitUntil("outage accepted") { await fixture.center.deliveredTitles.count == 1 }
            }
            await fixture.ingestRecovery()
            await fixture.runtime.ingest(.success(hostID: peer.id, latency: .milliseconds(10)))
            await waitUntil("recovery checked") { await completions.count == 2 }
            if recoverFirst { await fixture.center.releaseAdd() }
            await waitUntil("late acceptance pairs recovery") { await fixture.center.deliveredTitles.count == 2 }
            let titles = await fixture.center.deliveredTitles
            XCTAssertEqual(titles, ["Internet connection lost", "Network path recovered"])
            await fixture.close()
        }
    }

    func testSkippedBroadOutageDoesNotAnnounceRecoveryAfterLaterGrant() async throws {
        let completions = NotificationCompletionCounter()
        let fixture = try NotificationModelFixture(
            alertTypes: [.internetLoss, .recovered], hasSecondHost: true,
            didDeliver: { Task { await completions.record() } }
        )
        let peer = try XCTUnwrap(fixture.peer)
        await fixture.center.resetPermission(to: .denied)
        fixture.model?.startRuntimeSubscriptions()
        await fixture.ingestDown()
        await fixture.runtime.ingest(.failure(hostID: peer.id, reason: .timeout))
        await waitUntil("path alert checked") { await completions.count == 1 }
        await fixture.center.resetPermission(to: .authorized)
        await fixture.ingestRecovery()
        await fixture.runtime.ingest(.success(hostID: peer.id, latency: .milliseconds(10)))
        await waitUntil("path recovery checked") { await completions.count == 2 }
        let titles = await fixture.center.deliveredTitles
        XCTAssertTrue(titles.isEmpty)
        await fixture.close()
    }

    func testModelDoesNotReplayBufferedBroadOutageAndPathRecoveryAfterHostPermissionWait() async throws {
        let finished = XCTestExpectation(description: "host and broad backlog completed")
        finished.expectedFulfillmentCount = 3
        let fixture = try NotificationModelFixture(
            alertTypes: [.hostDown, .recovered],
            hasSecondHost: true,
            didDeliver: { finished.fulfill() }
        )
        let peer = try XCTUnwrap(fixture.peer)
        let requestFinished = XCTestExpectation(description: "prompt finished")
        let request = Task {
            _ = await fixture.dispatcher.requestAuthorization()
            requestFinished.fulfill()
        }
        await waitUntil("prompt started") { await fixture.center.requestCount == 1 }
        fixture.model?.startRuntimeSubscriptions()
        await fixture.ingestDown()
        await waitUntil("host alert owns the permission wait") { await fixture.center.permissionReadCount >= 2 }
        fixture.model?.notificationRules.alertTypes.insert(.internetLoss)
        await fixture.model?.notificationRulesTask?.value
        await fixture.runtime.ingest(.failure(hostID: peer.id, reason: .timeout, timestamp: Date(timeIntervalSince1970: 100)))
        await fixture.ingestRecovery()
        await fixture.runtime.ingest(.success(hostID: peer.id, latency: .milliseconds(10), timestamp: Date(timeIntervalSince1970: 101)))
        await fixture.center.finishRequest(state: .authorized, returned: true)
        await fulfillment(of: [requestFinished, finished], timeout: 2)
        request.cancel()
        let deliveredTitles = await fixture.center.deliveredTitles
        XCTAssertTrue(deliveredTitles.isEmpty, "A broad outage and its queued path recovery retain check-only permission behavior.")
        await fixture.close()
    }

    private func checkModelHostDownAfterPermissionChange(_ change: NotificationModelChange) async throws {
        let deliveryFinished = XCTestExpectation(description: "runtime host-down delivery completed")
        let fixture = try NotificationModelFixture(didDeliver: { deliveryFinished.fulfill() })
        let requestFinished = XCTestExpectation(description: "prompt finished")
        let request = Task {
            _ = await fixture.dispatcher.requestAuthorization()
            requestFinished.fulfill()
        }
        await waitUntil("prompt started") { await fixture.center.requestCount == 1 }
        fixture.model?.startRuntimeSubscriptions()
        await fixture.ingestDown()
        await waitUntil("host-down reached the pending prompt") { await fixture.center.permissionReadCount >= 2 }
        switch change {
        case .unchanged: break
        case .recovered: await fixture.ingestRecovery()
        case .disabled:
            var host = fixture.host
            host.isEnabled = false
            await fixture.hostStore.upsert(host)
        case .muted:
            var host = fixture.host
            host.notifications = .muted
            await fixture.hostStore.upsert(host)
        case .deleted: await fixture.hostStore.delete(fixture.host.id)
        case .rulesDisabled: fixture.model?.notificationRules.isEnabled = false
        case .typeDisabled: fixture.model?.notificationRules.alertTypes.remove(.hostDown)
        }
        await fixture.center.finishRequest(state: .authorized, returned: true)
        await fulfillment(of: [requestFinished, deliveryFinished], timeout: 2)
        request.cancel()
        let deliveredTitles = await fixture.center.deliveredTitles
        XCTAssertEqual(deliveredTitles, change == .unchanged ? ["Edge is down"] : [], "Change while awaiting permission: \(change)")
        await fixture.close()
    }

    func testDeliverIsCheckOnlyForNotDeterminedAndDeniedAuthorization() async {
        let host = HostConfig(displayName: "Test Host", address: "1.1.1.1")
        for status in [NotificationPermissionState.notDetermined, .denied] {
            let probe = NotificationOperationProbe(state: status)
            let log = NotificationLogProbe()
            let dispatcher = MacNotificationDispatcher(logger: { log.append($0) }, operations: probe.operations)

            await dispatcher.deliver(.hostDown(hostID: host.id), hosts: [host])

            let titles = await probe.deliveredTitles
            let count = await probe.requestCount
            XCTAssertTrue(titles.isEmpty, "status \(status.rawValue) must drop alerts")
            XCTAssertEqual(count, 0, "background delivery must never prompt")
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
        let host = HostConfig(displayName: "Test Host", address: "1.1.1.1")
        let probe = NotificationOperationProbe(state: .authorized)
        let log = NotificationLogProbe()
        var backend = probe.operations
        backend.add = { _ in try await Task.sleep(for: .seconds(2)) }
        let dispatcher = MacNotificationDispatcher(
            logger: { log.append($0) }, operations: backend, scheduleTimeout: .milliseconds(50)
        )
        await dispatcher.deliver(.hostDown(hostID: host.id), hosts: [host])
        let delivered = await dispatcher.deliverIfAuthorized(.hostDown(hostID: host.id), hosts: [host])
        XCTAssertEqual(delivered, .unconfirmed)
        XCTAssertEqual(log.messages().filter { $0.contains("delivery timed out") }.count, 2)
    }

    func testDeliverSchedulesWithoutPromptingWhenAuthorized() async {
        let host = HostConfig(displayName: "Test Host", address: "1.1.1.1")
        let probe = NotificationOperationProbe(state: .authorized)
        let dispatcher = MacNotificationDispatcher(logger: { _ in }, operations: probe.operations)

        await dispatcher.deliver(.hostDown(hostID: host.id), hosts: [host])

        let titles = await probe.deliveredTitles
        let count = await probe.requestCount
        XCTAssertEqual(count, 0)
        XCTAssertEqual(titles, ["Test Host is down"])
    }

    @MainActor
    func testLaunchPermissionRequestFiresOnlyWhenEnabledAndNotDetermined() async throws {
        let defaults = UITestingEnvironment.defaults
        let savedRules = defaults.notificationRules
        defer { defaults.notificationRules = savedRules }
        let suite = "NotificationDispatcherTests.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }

        defaults.notificationRules = NotificationRuleSet(isEnabled: true)
        let enabledFake = NotificationOperationProbe(state: .notDetermined)
        let enabledModel = PingScopeModel(
            cloudSyncDefaultsSuiteName: suite,
            notificationDispatcher: MacNotificationDispatcher(operations: enabledFake.operations)
        )
        enabledModel.refreshNotificationPermission()
        await waitUntil("launch permission request") { await enabledFake.requestCount == 1 }
        await enabledFake.finishRequest(state: .authorized, returned: true)
        let enabledCount = await enabledFake.requestCount
        XCTAssertEqual(enabledCount, 1, "enabled alerts with undetermined permission should prompt once at launch")

        defaults.notificationRules = NotificationRuleSet(isEnabled: false)
        let disabledFake = NotificationOperationProbe(state: .notDetermined)
        let disabledModel = PingScopeModel(
            cloudSyncDefaultsSuiteName: suite,
            notificationDispatcher: MacNotificationDispatcher(operations: disabledFake.operations)
        )
        disabledModel.refreshNotificationPermission()
        let stateDeadline = ContinuousClock.now.advanced(by: .seconds(1))
        while disabledModel.notificationPermissionState != .notDetermined,
              ContinuousClock.now < stateDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(disabledModel.notificationPermissionState, .notDetermined)
        let disabledCount = await disabledFake.requestCount
        XCTAssertEqual(disabledCount, 0, "disabled rules must not trigger the launch prompt")
    }

    func testUnconfirmedTestNotificationDoesNotReportFailure() async throws {
        let fixture = try NotificationModelFixture(scheduleTimeout: .milliseconds(50))
        let model = try XCTUnwrap(fixture.model)
        await fixture.center.resetPermission(to: .authorized)
        await fixture.center.holdNextAdd()
        model.sendTestNotification()
        await waitUntil("test response") { await model.notificationRequestMessage != "Scheduling test..." }
        XCTAssertEqual(model.notificationRequestMessage, "macOS hasn't confirmed the test notification yet.")
        await fixture.center.releaseAdd()
        await waitUntil("late acceptance") { await fixture.center.deliveredTitles.count == 1 }
        await fixture.close()
    }

    func testGatewayWhileUnauthorizedIsNotAnnouncedWhenPermissionChanges() async throws {
        for state in [NotificationPermissionState.denied, .notDetermined] {
            let fixture = try NotificationModelFixture(alertTypes: [.networkChange])
            let model = try XCTUnwrap(fixture.model)
            await fixture.center.resetPermission(to: state)
            let first = HostConfig.defaultGatewayHost(address: "192.168.1.1")
            let second = HostConfig.defaultGatewayHost(address: "192.168.2.1")
            model.handleGatewayObservation(.detected(first), resolvedHost: nil)
            model.handleGatewayObservation(.detected(second), resolvedHost: nil)
            await model.gatewayDeliveryTask?.value
            await fixture.center.resetPermission(to: .authorized)
            model.handleGatewayObservation(.detected(second), resolvedHost: nil)
            await model.gatewayDeliveryTask?.value
            let stale = await fixture.center.addAttempts
            let prompts = await fixture.center.requestCount
            XCTAssertEqual(stale, 0)
            XCTAssertEqual(prompts, 0)
            model.handleGatewayObservation(.detected(first), resolvedHost: nil)
            await model.gatewayDeliveryTask?.value
            let total = await fixture.center.addAttempts
            XCTAssertEqual(total, 1)
            await fixture.close()
        }
    }

    func testRejectedHostAlertRetriesOnceWithTheSameRequest() async {
        let center = NotificationOperationProbe(state: .authorized)
        let dispatcher = MacNotificationDispatcher(logger: nil, operations: center.operations)
        let host = HostConfig.defaultInternet
        await center.failNextAdd()
        await dispatcher.deliver(.hostDown(hostID: host.id), hosts: [host])
        let attempts = await center.addAttempts
        let titles = await center.deliveredTitles
        let ids = await center.requestIDs
        XCTAssertEqual(attempts, 2)
        XCTAssertEqual(Set(ids).count, 1)
        XCTAssertEqual(titles.count, 1)
    }

    func testGatewayTimeoutDoesNotRetryAnUnconfirmedChange() async throws {
        let fixture = try NotificationModelFixture(alertTypes: [.networkChange], scheduleTimeout: .milliseconds(50))
        let model = try XCTUnwrap(fixture.model)
        await fixture.center.resetPermission(to: .authorized)
        await fixture.center.holdNextAdd()
        let first = HostConfig.defaultGatewayHost(address: "192.168.1.1")
        let second = HostConfig.defaultGatewayHost(address: "192.168.2.1")
        model.handleGatewayObservation(.detected(first), resolvedHost: nil)
        for _ in 0..<2 {
            model.handleGatewayObservation(.detected(second), resolvedHost: nil)
            await model.gatewayDeliveryTask?.value
        }
        await fixture.center.releaseAdd()
        await waitUntil("late acceptance") { await fixture.center.deliveredTitles.count > 0 }
        let attempts = await fixture.center.addAttempts
        XCTAssertEqual(attempts, 1)
        await fixture.close()
    }

    func testInternetLossMessageDescribesThresholdInsteadOfEveryHost() async {
        let center = NotificationOperationProbe(state: .authorized)
        let dispatcher = MacNotificationDispatcher(logger: nil, operations: center.operations)
        await dispatcher.deliver(.internetLoss, hosts: [], waitForPendingAuthorization: false)
        let messages = await center.deliveredBodies
        XCTAssertEqual(messages, ["Failed probes reached your internet-loss threshold."])
    }

    func testNoInternetPathAlertHonorsSelectionAndIgnoresRepeatObservations() async throws {
        let fixture = try NotificationModelFixture()
        let model = try XCTUnwrap(fixture.model)
        await fixture.center.resetPermission(to: .authorized)
        model.enabledNetworkStatusAlerts = [.noInternet]
        let alert = try XCTUnwrap(model.handleNetworkStatus(.noInternet))
        await alert.value
        XCTAssertNil(model.handleNetworkStatus(.noInternet, forceRestart: true))
        model.enabledNetworkStatusAlerts = []
        XCTAssertNil(model.handleNetworkStatus(.notConnected))
        XCTAssertNil(model.handleNetworkStatus(.noInternet))
        model.handleGatewayObservation(.detected(.defaultGatewayHost(address: "192.168.1.1")), resolvedHost: nil)
        XCTAssertEqual(model.currentNetworkStatus, .noInternet, "A gateway cannot override an unavailable system path")
        let delivered = await fixture.center.deliveredTitles
        XCTAssertEqual(delivered, ["No Internet"])
        await fixture.close()
    }

    func testGatewayChangeSurvivesMissingRouteAndRetriesOnlyFailedDelivery() async throws {
        for loseRoute in [false, true] {
            let fixture = try NotificationModelFixture(alertTypes: [.networkChange])
            let model = try XCTUnwrap(fixture.model)
            await fixture.center.resetPermission(to: .authorized)
            let first = HostConfig.defaultGatewayHost(address: "192.168.1.1")
            let second = HostConfig.defaultGatewayHost(address: "192.168.2.1")
            model.handleGatewayObservation(.detected(first), resolvedHost: nil)
            if loseRoute {
                model.handleGatewayObservation(.notFound, resolvedHost: nil)
                XCTAssertEqual(model.currentNetworkStatus, .connected, "A route lookup miss cannot override the system path")
            }
            await fixture.center.failNextAdd()
            model.handleGatewayObservation(.detected(second), resolvedHost: nil)
            await model.gatewayDeliveryTask?.value
            XCTAssertEqual(model.currentNetworkStatus, .connected)
            let afterFailure = await fixture.center.deliveredTitles
            XCTAssertEqual(afterFailure, ["Network changed"], "a stable route may not be observed again for 30 minutes")
            for _ in 0..<2 {
                model.handleGatewayObservation(.detected(second), resolvedHost: nil)
                await model.gatewayDeliveryTask?.value
            }
            let titles = await fixture.center.deliveredTitles
            XCTAssertEqual(titles, ["Network changed"])
            await fixture.close()
        }
    }

    private func waitUntil(
        _ description: String,
        file: StaticString = #filePath,
        line: UInt = #line,
        condition: @escaping @Sendable () async -> Bool
    ) async {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(1))
        while !(await condition()), clock.now < deadline {
            try? await Task.sleep(for: .milliseconds(1))
        }
        let satisfied = await condition()
        XCTAssertTrue(satisfied, description, file: file, line: line)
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

private actor NotificationOperationProbe {
    private var state: NotificationPermissionState
    private var requestResult = AsyncFirstResult<Bool>()
    private var requestThrows = false
    private var nextPermissionReadGate: (gate: AsyncFirstResult<Void>, returnCurrentState: Bool)?
    private var permissionReadsToSkip = 0
    private(set) var requestCount = 0
    private(set) var cancelledRequestCount = 0
    private(set) var permissionReadCount = 0
    private(set) var deliveredTitles: [String] = []
    private(set) var deliveredBodies: [String] = []

    init(state: NotificationPermissionState) {
        self.state = state
    }

    nonisolated var operations: MacNotificationOperations {
        MacNotificationOperations(
            permissionState: { await self.readPermission() },
            requestAuthorization: { try await self.request() },
            add: { try await self.record($0.content.title, body: $0.content.body, identifier: $0.identifier) }
        )
    }

    func finishRequest(state: NotificationPermissionState, returned: Bool, throwsError: Bool = false) async {
        self.state = state
        requestThrows = throwsError
        await requestResult.finish(returned)
    }

    func resetPermission(to state: NotificationPermissionState) {
        self.state = state
        requestResult = AsyncFirstResult<Bool>()
        requestThrows = false
    }

    func holdNextPermissionRead(returnCurrentStateAfterRelease: Bool = false, skippingReads: Int = 0) -> AsyncFirstResult<Void> {
        let gate = AsyncFirstResult<Void>()
        nextPermissionReadGate = (gate, returnCurrentStateAfterRelease)
        permissionReadsToSkip = skippingReads
        return gate
    }

    private func readPermission() async -> NotificationPermissionState {
        let observedState = state
        let gate = permissionReadsToSkip == 0 ? nextPermissionReadGate : nil
        if permissionReadsToSkip > 0 {
            permissionReadsToSkip -= 1
        } else {
            nextPermissionReadGate = nil
        }
        permissionReadCount += 1
        if let gate {
            _ = try? await gate.gate.value()
            if gate.returnCurrentState { return state }
        }
        return observedState
    }

    private func request() async throws -> Bool {
        requestCount += 1
        do {
            let returned = try await requestResult.value()
            if requestThrows { throw NotificationOperationError.forced }
            return returned
        } catch is CancellationError {
            cancelledRequestCount += 1
            throw CancellationError()
        }
    }

    private var shouldFailAdd = false
    func failNextAdd() { shouldFailAdd = true }

    private var shouldHoldAdd = false
    private var pendingAdd: CheckedContinuation<Void, Never>?
    private(set) var addAttempts = 0

    func holdNextAdd() { shouldHoldAdd = true }
    func releaseAdd() {
        shouldHoldAdd = false
        pendingAdd?.resume()
        pendingAdd = nil
    }

    private(set) var requestIDs: [String] = []
    private func record(_ title: String, body: String, identifier: String) async throws {
        requestIDs.append(identifier)
        addAttempts += 1
        if shouldHoldAdd {
            shouldHoldAdd = false
            await withCheckedContinuation { pendingAdd = $0 }
        }
        if shouldFailAdd {
            shouldFailAdd = false
            throw NotificationOperationError.forced
        }
        deliveredTitles.append(title)
        deliveredBodies.append(body)
    }
}

private enum NotificationOperationError: Error { case forced }

private actor NotificationCompletionCounter {
    private(set) var count = 0
    func record() { count += 1 }
}

private enum NotificationModelChange: Equatable {
    case unchanged, recovered, disabled, muted, deleted, rulesDisabled, typeDisabled
}

@MainActor
private final class NotificationModelFixture {
    let center = NotificationOperationProbe(state: .notDetermined)
    let dispatcher: MacNotificationDispatcher
    let host: HostConfig
    let peer: HostConfig?
    let hostStore: HostStore
    let runtime: PingRuntime
    var model: PingScopeModel?
    private let suiteName = "MacNotificationDispatcherTests.\(UUID().uuidString)"
    private let defaults: UserDefaults
    private let directory: URL
    private let savedSettings: [String: Any?]

    init(
        alertTypes: Set<AlertType> = [.hostDown],
        hasSecondHost: Bool = false,
        scheduleTimeout: Duration = .seconds(5),
        didDeliver: (@Sendable () -> Void)? = nil
    ) throws {
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(suiteName, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        savedSettings = Dictionary(uniqueKeysWithValues: ["notificationRules", "widgetsEnabled", "enabledNetworkStatusAlerts"].map {
            ($0, UITestingEnvironment.defaults.object(forKey: $0))
        })
        let rules = NotificationRuleSet(cooldown: .zero, alertTypes: alertTypes)
        UITestingEnvironment.defaults.notificationRules = rules
        UITestingEnvironment.defaults.set(false, forKey: "widgetsEnabled")
        host = HostConfig(
            displayName: "Edge",
            address: "1.1.1.1",
            thresholds: LatencyThresholds(downAfterFailures: 1)
        )
        peer = hasSecondHost ? HostConfig(
            displayName: "Peer",
            address: "8.8.8.8",
            thresholds: LatencyThresholds(downAfterFailures: 1)
        ) : nil
        let hosts = [host] + (peer.map { [$0] } ?? [])
        try UserDefaultsSharedHostStore(defaults: defaults, legacyPlatform: .macOS).save(
            SharedHostStoreState(hosts: hosts, primaryHostID: host.id)
        )
        hostStore = HostStore(defaultHosts: hosts, primaryHostID: host.id)
        runtime = PingRuntime(
            hostStore: hostStore,
            scheduler: MeasurementScheduler(probeFactory: NotificationTestProbeFactory()),
            notificationRules: rules
        )
        dispatcher = MacNotificationDispatcher(logger: nil, operations: center.operations, scheduleTimeout: scheduleTimeout)
        model = PingScopeModel(
            cloudSyncDefaultsSuiteName: suiteName,
            runtimeOverride: runtime,
            historyDatabaseURL: directory.appendingPathComponent("History.sqlite"),
            notificationDispatcher: dispatcher,
            notificationDeliveryObserver: didDeliver
        )
    }

    func ingestDown() async {
        await runtime.ingest(.failure(hostID: host.id, reason: .timeout, timestamp: Date(timeIntervalSince1970: 100)))
    }

    func ingestRecovery() async {
        await runtime.ingest(.success(hostID: host.id, latency: .milliseconds(10), timestamp: Date(timeIntervalSince1970: 101)))
    }

    func close() async {
        model?.stop()
        model = nil
        await runtime.stop()
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: directory)
        for (key, value) in savedSettings {
            UITestingEnvironment.defaults.set(value, forKey: key)
        }
    }
}

private struct NotificationTestProbeFactory: ProbeFactory {
    func makeProbe(for method: PingMethod) async -> any PingProbe { NotificationTestProbe() }
}

private struct NotificationTestProbe: PingProbe {
    func measure(_ host: HostConfig) async -> PingResult {
        .failure(hostID: host.id, reason: .cancelled)
    }
}
