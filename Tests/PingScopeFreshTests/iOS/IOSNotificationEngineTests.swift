import Foundation
import PingScopeCore
import PingScopeiOS
import XCTest

final class IOSNotificationEngineTests: XCTestCase {
    func testNotificationRequestsMatchMacAlertSemantics() throws {
        let host = HostConfig(
            id: UUID(uuidString: "10000000-0000-0000-0000-000000000001")!,
            displayName: "Office DNS",
            address: "1.1.1.1"
        )
        let hosts = [host]

        XCTAssertEqual(
            PingScopeIOSNotificationRequest(decision: .hostDown(hostID: host.id), hosts: hosts),
            .init(title: "Office DNS is down", body: "PingScope has reached the configured failure threshold.")
        )
        XCTAssertEqual(
            PingScopeIOSNotificationRequest(decision: .recovered(hostID: host.id), hosts: hosts),
            .init(title: "Office DNS recovered", body: "Latency measurements are receiving responses again.")
        )
        XCTAssertEqual(
            PingScopeIOSNotificationRequest(decision: .highLatency(hostID: host.id), hosts: hosts),
            .init(title: "High latency on Office DNS", body: "Latency crossed the configured notification threshold.")
        )
        XCTAssertEqual(
            PingScopeIOSNotificationRequest(decision: .internetLoss, hosts: hosts),
            .init(title: "Internet connection lost", body: "All enabled hosts are currently failing.")
        )
    }

    func testAuthorizedAndProvisionalCentersScheduleButUnauthorizedCentersDoNot() async {
        for authorization in [
            PingScopeIOSNotificationAuthorization.authorized,
            .provisional,
            .denied,
            .notDetermined
        ] {
            let center = RecordingIOSNotificationCenter(authorization: authorization)
            let host = makeHost()
            let engine = PingScopeIOSNotificationEngine(center: center, hosts: [host])
            await engine.ingest(
                failure(host: host, at: Date(timeIntervalSince1970: 1)),
                previousStatus: .healthy,
                currentStatus: .down
            )

            let requests = await center.requests()
            if authorization == .authorized || authorization == .provisional {
                XCTAssertEqual(requests.map(\.title), ["Test Host is down"])
            } else {
                XCTAssertTrue(requests.isEmpty)
            }
        }
    }

    func testCoreRulesHostPolicyAndCooldownGateScheduledNotifications() async {
        let center = RecordingIOSNotificationCenter(authorization: .authorized)
        var muted = makeHost()
        muted.notifications = .muted
        let engine = PingScopeIOSNotificationEngine(
            center: center,
            rules: NotificationRuleSet(cooldown: .seconds(300), alertTypes: [.hostDown]),
            hosts: [muted]
        )
        let start = Date(timeIntervalSince1970: 1_000)

        await engine.ingest(failure(host: muted, at: start), previousStatus: .healthy, currentStatus: .down)
        var requests = await center.requests()
        XCTAssertTrue(requests.isEmpty)

        var enabled = muted
        enabled.notifications = .inherit
        await engine.update(hosts: [enabled], includesAllHosts: false)
        await engine.ingest(failure(host: enabled, at: start), previousStatus: .healthy, currentStatus: .down)
        await engine.ingest(failure(host: enabled, at: start.addingTimeInterval(30)), previousStatus: .healthy, currentStatus: .down)
        await engine.ingest(failure(host: enabled, at: start.addingTimeInterval(301)), previousStatus: .healthy, currentStatus: .down)

        requests = await center.requests()
        XCTAssertEqual(requests.map(\.title), ["Test Host is down", "Test Host is down"])
    }

    func testFocusedHostDownThenRecoverySchedulesOneOfEach() async {
        let center = RecordingIOSNotificationCenter(authorization: .authorized)
        let host = makeHost()
        let engine = PingScopeIOSNotificationEngine(center: center, hosts: [host])
        let start = Date(timeIntervalSince1970: 1_500)

        await engine.ingest(failure(host: host, at: start), previousStatus: .healthy, currentStatus: .down)
        await engine.ingest(
            .success(hostID: host.id, latency: .milliseconds(20), timestamp: start.addingTimeInterval(1)),
            previousStatus: .down,
            currentStatus: .healthy
        )

        let requests = await center.requests()
        XCTAssertEqual(requests.map(\.title), ["Test Host is down", "Test Host recovered"])
    }

    func testAuthorizationRequestIsForwardedOnlyWhileNotDetermined() async {
        let undecidedCenter = RecordingIOSNotificationCenter(
            authorization: .notDetermined,
            requestAuthorizationResult: true
        )
        let undecidedEngine = PingScopeIOSNotificationEngine(center: undecidedCenter)
        let undecidedResult = await undecidedEngine.requestAuthorizationIfNeeded()
        let undecidedRequestCount = await undecidedCenter.authorizationRequestCount()
        let undecidedStatusCallCount = await undecidedCenter.authorizationStatusCallCount()
        XCTAssertTrue(undecidedResult)
        XCTAssertEqual(undecidedRequestCount, 1)
        XCTAssertEqual(undecidedStatusCallCount, 2)

        let authorizedCenter = RecordingIOSNotificationCenter(authorization: .authorized)
        let authorizedEngine = PingScopeIOSNotificationEngine(center: authorizedCenter)
        let authorizedResult = await authorizedEngine.requestAuthorizationIfNeeded()
        let authorizedRequestCount = await authorizedCenter.authorizationRequestCount()
        let authorizedStatusCallCount = await authorizedCenter.authorizationStatusCallCount()
        XCTAssertTrue(authorizedResult)
        XCTAssertEqual(authorizedRequestCount, 0)
        XCTAssertEqual(authorizedStatusCallCount, 1)
    }

    func testHighLatencyUsesCoreConsecutiveSampleRule() async {
        let center = RecordingIOSNotificationCenter(authorization: .authorized)
        let host = makeHost()
        let engine = PingScopeIOSNotificationEngine(
            center: center,
            rules: NotificationRuleSet(
                cooldown: .seconds(300),
                alertTypes: [.highLatency],
                latencyThreshold: .milliseconds(250),
                highLatencyConsecutiveSamples: 3
            ),
            hosts: [host]
        )

        for offset in 0..<3 {
            let result = PingResult.success(
                hostID: host.id,
                latency: .milliseconds(300),
                timestamp: Date(timeIntervalSince1970: Double(offset))
            )
            await engine.ingest(result, previousStatus: .healthy, currentStatus: .healthy)
        }

        let requests = await center.requests()
        XCTAssertEqual(requests.map(\.title), ["High latency on Test Host"])
    }

    func testPersistedNotificationRuleSourceLoadsCustomRulesAndFallsBackToDefaults() throws {
        let suiteName = "IOSNotificationEngineTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let customRules = NotificationRuleSet(
            isEnabled: true,
            cooldown: .seconds(17),
            alertTypes: [.highLatency],
            latencyThreshold: .milliseconds(432),
            highLatencyConsecutiveSamples: 7,
            notifyOnRecovery: false
        )
        defaults.set(try JSONEncoder().encode(customRules), forKey: "notificationRules")

        XCTAssertEqual(
            PingScopeIOSNotificationRuleSource.persistedRules(in: defaults),
            customRules
        )
        defaults.removeObject(forKey: "notificationRules")
        XCTAssertEqual(
            PingScopeIOSNotificationRuleSource.persistedRules(in: defaults),
            NotificationRuleSet()
        )
    }

    func testInjectedRulesAndMidRunUpdateChangeScheduledBehavior() async {
        let center = RecordingIOSNotificationCenter(authorization: .authorized)
        let host = makeHost()
        let engine = PingScopeIOSNotificationEngine(
            center: center,
            rules: NotificationRuleSet(
                cooldown: .zero,
                alertTypes: [.highLatency, .recovered],
                latencyThreshold: .milliseconds(400),
                highLatencyConsecutiveSamples: 2,
                notifyOnRecovery: false
            ),
            hosts: [host]
        )

        await engine.ingest(
            failure(host: host, at: Date(timeIntervalSince1970: 1)),
            previousStatus: .healthy,
            currentStatus: .down
        )
        await engine.ingest(
            .success(hostID: host.id, latency: .milliseconds(300), timestamp: Date(timeIntervalSince1970: 2)),
            previousStatus: .down,
            currentStatus: .healthy
        )
        await engine.ingest(
            .success(hostID: host.id, latency: .milliseconds(300), timestamp: Date(timeIntervalSince1970: 3)),
            previousStatus: .healthy,
            currentStatus: .healthy
        )
        let requestsBeforeUpdate = await center.requests()
        XCTAssertTrue(requestsBeforeUpdate.isEmpty)

        await engine.update(rules: NotificationRuleSet(
            cooldown: .zero,
            alertTypes: [.highLatency, .recovered],
            latencyThreshold: .milliseconds(250),
            highLatencyConsecutiveSamples: 2,
            notifyOnRecovery: true
        ))
        await engine.ingest(
            .success(hostID: host.id, latency: .milliseconds(300), timestamp: Date(timeIntervalSince1970: 4)),
            previousStatus: .healthy,
            currentStatus: .healthy
        )
        await engine.ingest(
            .success(hostID: host.id, latency: .milliseconds(300), timestamp: Date(timeIntervalSince1970: 5)),
            previousStatus: .healthy,
            currentStatus: .healthy
        )
        await engine.ingest(
            .success(hostID: host.id, latency: .milliseconds(20), timestamp: Date(timeIntervalSince1970: 6)),
            previousStatus: .down,
            currentStatus: .healthy
        )

        let requests = await center.requests()
        XCTAssertEqual(requests.map(\.title), ["High latency on Test Host", "Test Host recovered"])
    }

    func testAuthorizationIsCachedAcrossSamplesAndRefreshObservesDenialAndGrant() async {
        let center = RecordingIOSNotificationCenter(authorization: .authorized)
        let host = makeHost()
        let engine = PingScopeIOSNotificationEngine(
            center: center,
            rules: NotificationRuleSet(cooldown: .zero, alertTypes: [.hostDown]),
            hosts: [host]
        )

        var refreshedAuthorization = await engine.refreshAuthorization()
        XCTAssertEqual(refreshedAuthorization, .authorized)
        await engine.ingest(
            failure(host: host, at: Date(timeIntervalSince1970: 1)),
            previousStatus: .healthy,
            currentStatus: .down
        )
        await engine.ingest(
            failure(host: host, at: Date(timeIntervalSince1970: 2)),
            previousStatus: .healthy,
            currentStatus: .down
        )
        var authorizationStatusCallCount = await center.authorizationStatusCallCount()
        var requestCount = await center.requests().count
        XCTAssertEqual(authorizationStatusCallCount, 1)
        XCTAssertEqual(requestCount, 2)

        await center.setAuthorization(.denied)
        refreshedAuthorization = await engine.refreshAuthorization()
        XCTAssertEqual(refreshedAuthorization, .denied)
        await engine.ingest(
            failure(host: host, at: Date(timeIntervalSince1970: 3)),
            previousStatus: .healthy,
            currentStatus: .down
        )
        authorizationStatusCallCount = await center.authorizationStatusCallCount()
        requestCount = await center.requests().count
        XCTAssertEqual(authorizationStatusCallCount, 2)
        XCTAssertEqual(requestCount, 2)

        await center.setAuthorization(.authorized)
        refreshedAuthorization = await engine.refreshAuthorization()
        XCTAssertEqual(refreshedAuthorization, .authorized)
        await engine.ingest(
            failure(host: host, at: Date(timeIntervalSince1970: 4)),
            previousStatus: .healthy,
            currentStatus: .down
        )
        authorizationStatusCallCount = await center.authorizationStatusCallCount()
        requestCount = await center.requests().count
        XCTAssertEqual(authorizationStatusCallCount, 3)
        XCTAssertEqual(requestCount, 3)
    }

    func testAllHostsInternetLossSchedulesOnceAndNetworkChangeStaysOffByDefault() async {
        let center = RecordingIOSNotificationCenter(authorization: .authorized)
        let first = makeHost(id: UUID(uuidString: "20000000-0000-0000-0000-000000000001")!, name: "First")
        let second = makeHost(id: UUID(uuidString: "20000000-0000-0000-0000-000000000002")!, name: "Second")
        let engine = PingScopeIOSNotificationEngine(center: center, hosts: [first, second], includesAllHosts: true)
        let date = Date(timeIntervalSince1970: 2_000)

        await engine.ingest(failure(host: first, at: date), previousStatus: .healthy, currentStatus: .down)
        await engine.ingest(failure(host: second, at: date), previousStatus: .healthy, currentStatus: .down)
        await engine.evaluateNetworkChange(previousGateway: "192.168.1.1", currentGateway: "10.0.0.1", at: date)

        let requests = await center.requests()
        XCTAssertEqual(requests.filter { $0.title == "Internet connection lost" }.count, 1)
        XCTAssertFalse(requests.contains { $0.title == "Network changed" })
    }

    func testUnsupportedHostsDoNotDelayInternetLossOrScheduleTransitions() async throws {
        let first = makeHost(name: "First")
        let second = makeHost(name: "Second")
        let template = makeHost(name: "Future protocol")
        var encoded = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(template)) as? [String: Any])
        encoded["method"] = "future-datagram-v2"
        let unsupported = try JSONDecoder().decode(HostConfig.self, from: JSONSerialization.data(withJSONObject: encoded))
        let center = RecordingIOSNotificationCenter(authorization: .authorized)
        let engine = PingScopeIOSNotificationEngine(
            center: center, rules: NotificationRuleSet(alertTypes: [.internetLoss]),
            hosts: [first, unsupported, second], includesAllHosts: true
        )
        let date = Date(timeIntervalSince1970: 2_400)
        await engine.ingest(failure(host: first, at: date), previousStatus: .healthy, currentStatus: .down)
        await engine.ingest(failure(host: second, at: date), previousStatus: .healthy, currentStatus: .down)
        let requests = await center.requests()
        XCTAssertEqual(requests.map(\.title), ["Internet connection lost"],
                       "an unmeasurable host must not block the supported hosts' aggregate outage")

        let focusedCenter = RecordingIOSNotificationCenter(authorization: .authorized)
        let focusedEngine = PingScopeIOSNotificationEngine(
            center: focusedCenter, rules: NotificationRuleSet(alertTypes: [.hostDown]), hosts: [unsupported]
        )
        await focusedEngine.ingest(failure(host: unsupported, at: date), previousStatus: .healthy, currentStatus: .down)
        let focusedRequests = await focusedCenter.requests()
        XCTAssertTrue(focusedRequests.isEmpty, "a supplied result cannot bypass unsupported-method eligibility")
    }

    func testStartingAReconfiguredAllHostsScopeDoesNotReuseStaleResultsForInternetLoss() async {
        let center = RecordingIOSNotificationCenter(authorization: .authorized)
        let first = makeHost(id: UUID(), name: "First")
        let second = makeHost(id: UUID(), name: "Second")
        let engine = PingScopeIOSNotificationEngine(
            center: center,
            rules: NotificationRuleSet(cooldown: .zero, alertTypes: [.internetLoss]),
            hosts: [first, second],
            includesAllHosts: true
        )
        let date = Date(timeIntervalSince1970: 2_500)

        await engine.ingest(failure(host: first, at: date), previousStatus: .healthy, currentStatus: .down)
        await engine.ingest(failure(host: second, at: date), previousStatus: .healthy, currentStatus: .down)
        await engine.update(hosts: [first, second], includesAllHosts: true)
        await engine.ingest(
            failure(host: first, at: date.addingTimeInterval(1)),
            previousStatus: .healthy,
            currentStatus: .down
        )

        let requests = await center.requests()
        XCTAssertEqual(requests.filter { $0.title == "Internet connection lost" }.count, 1)
    }

    func testDisabledRulesScheduleNothing() async {
        let center = RecordingIOSNotificationCenter(authorization: .authorized)
        let host = makeHost()
        let engine = PingScopeIOSNotificationEngine(
            center: center,
            rules: NotificationRuleSet(isEnabled: false),
            hosts: [host]
        )

        await engine.ingest(
            failure(host: host, at: Date(timeIntervalSince1970: 3_000)),
            previousStatus: .healthy,
            currentStatus: .down
        )

        let requests = await center.requests()
        XCTAssertTrue(requests.isEmpty)
    }

    func testFailedScheduleDoesNotBurnCooldownAndLaterSuccessCommits() async {
        let center = ControlledIOSNotificationCenter(authorization: .authorized, failSchedules: true)
        let host = makeHost()
        let engine = PingScopeIOSNotificationEngine(
            center: center,
            rules: NotificationRuleSet(cooldown: .seconds(300), alertTypes: [.hostDown]),
            hosts: [host]
        )
        let start = Date(timeIntervalSince1970: 4_000)

        await engine.ingest(
            failure(host: host, at: start),
            previousStatus: .healthy,
            currentStatus: .down
        )
        let afterFailure = await center.scheduleAttemptCount()
        XCTAssertEqual(afterFailure, 1)
        let requestsAfterFailure = await center.recordedRequests()
        XCTAssertTrue(requestsAfterFailure.isEmpty)

        // A later success inside the cooldown window must still schedule
        // because the failed attempt did not commit a cooldown.
        await center.setFailSchedules(false)
        await engine.ingest(
            failure(host: host, at: start.addingTimeInterval(30)),
            previousStatus: .healthy,
            currentStatus: .down
        )
        let afterSuccess = await center.scheduleAttemptCount()
        XCTAssertEqual(afterSuccess, 2)
        let recorded = await center.recordedRequests()
        XCTAssertEqual(recorded.map(\.title), ["Test Host is down"])

        // The success committed the cooldown: a third attempt is suppressed.
        await engine.ingest(
            failure(host: host, at: start.addingTimeInterval(60)),
            previousStatus: .healthy,
            currentStatus: .down
        )
        let afterCooldown = await center.scheduleAttemptCount()
        XCTAssertEqual(afterCooldown, 2)
        let authorizationCalls = await center.authorizationStatusCallCount()
        XCTAssertEqual(
            authorizationCalls,
            2,
            "a failed schedule clears the cached authorization; the next ingest re-reads it once"
        )
    }

    func testOverlappingDuplicateScheduleOnlySchedulesOnce() async throws {
        let center = ControlledIOSNotificationCenter(authorization: .authorized, blockNextSchedule: true)
        addTeardownBlock { await center.releaseSchedule() }
        let host = makeHost()
        let engine = PingScopeIOSNotificationEngine(
            center: center,
            rules: NotificationRuleSet(cooldown: .seconds(300), alertTypes: [.hostDown]),
            hosts: [host]
        )
        await engine.refreshAuthorization()
        let start = Date(timeIntervalSince1970: 4_100)
        let firstResult = failure(host: host, at: start)
        let engineForTask = engine

        let finished = expectation(description: "First notification schedule finishes")
        let first = Task {
            await engineForTask.ingest(
                firstResult,
                previousStatus: .healthy,
                currentStatus: .down
            )
            finished.fulfill()
        }
        defer { first.cancel() }
        try await center.waitForScheduleStart()
        // A duplicate transition arrives while the first schedule is in flight.
        await engine.ingest(
            failure(host: host, at: start.addingTimeInterval(1)),
            previousStatus: .healthy,
            currentStatus: .down
        )
        await center.releaseSchedule()
        await fulfillment(of: [finished], timeout: 1)

        let attempts = await center.scheduleAttemptCount()
        XCTAssertEqual(attempts, 1, "the in-flight key must dedupe overlapping schedules")
        let recorded = await center.recordedRequests()
        XCTAssertEqual(recorded.map(\.title), ["Test Host is down"])
    }

    func testHighLatencyDeliveryPreservesSamplesArrivingDuringSchedule() async throws {
        for resetsStreak in [false, true] {
            let center = ControlledIOSNotificationCenter(authorization: .authorized, blockNextSchedule: true)
            let host = makeHost()
            let engine = PingScopeIOSNotificationEngine(
                center: center,
                rules: NotificationRuleSet(
                    cooldown: .zero, alertTypes: [.highLatency],
                    latencyThreshold: .milliseconds(100), highLatencyConsecutiveSamples: 3
                ),
                hosts: [host]
            )
            let start = Date(timeIntervalSince1970: 4_150)
            func result(_ offset: TimeInterval, slow: Bool = true) -> PingResult {
                .success(
                    hostID: host.id, latency: .milliseconds(slow ? 500 : 10),
                    timestamp: start.addingTimeInterval(offset)
                )
            }
            await engine.ingest(result(0), previousStatus: .healthy, currentStatus: .degraded)
            await engine.ingest(result(1), previousStatus: .degraded, currentStatus: .degraded)
            let candidateResult = result(2)
            let finished = XCTestExpectation(description: "Held high-latency schedule finishes")
            let cleanupFinished = XCTestExpectation(description: "Held schedule finishes after cleanup")
            let first = Task {
                await engine.ingest(candidateResult, previousStatus: .degraded, currentStatus: .degraded)
                finished.fulfill()
                cleanupFinished.fulfill()
            }
            defer { first.cancel() }
            addTeardownBlock {
                await center.releaseSchedule()
                let completion = await XCTWaiter.fulfillment(of: [cleanupFinished], timeout: 1)
                XCTAssertEqual(completion, .completed)
            }
            try await center.waitForScheduleStart()
            if resetsStreak {
                await engine.ingest(result(3, slow: false), previousStatus: .degraded, currentStatus: .healthy)
            }
            await engine.ingest(result(4), previousStatus: .healthy, currentStatus: .degraded)
            await center.releaseSchedule()
            guard await XCTWaiter.fulfillment(of: [finished], timeout: 1) == .completed else {
                throw ControlledNotificationError.scheduleStartTimedOut
            }

            await engine.ingest(result(5), previousStatus: .degraded, currentStatus: .degraded)
            let beforeThreshold = await center.recordedRequests()
            XCTAssertEqual(beforeThreshold.count, 1, "delivery consumes only its original streak, reset=\(resetsStreak)")
            await engine.ingest(result(6), previousStatus: .degraded, currentStatus: .degraded)
            let afterThreshold = await center.recordedRequests()
            XCTAssertEqual(afterThreshold.map(\.title), ["High latency on Test Host", "High latency on Test Host"],
                           "the post-candidate sample must survive delivery, reset=\(resetsStreak)")
            await engine.ingest(result(7), previousStatus: .degraded, currentStatus: .degraded)
            let afterRearming = await center.recordedRequests()
            XCTAssertEqual(afterRearming.count, 2, "a committed streak still rearms at zero cooldown")
        }
    }

    func testDistinctCompletedLatencyStreakSurvivesPendingDeliveryWithoutDuplicates() async throws {
        for cooldown in [Duration.zero, .seconds(300)] {
            let center = ControlledIOSNotificationCenter(authorization: .authorized, blockNextSchedule: true)
            let host = makeHost()
            let engine = PingScopeIOSNotificationEngine(
                center: center,
                rules: NotificationRuleSet(
                    cooldown: cooldown, alertTypes: [.highLatency],
                    latencyThreshold: .milliseconds(100), highLatencyConsecutiveSamples: 3
                ),
                hosts: [host]
            )
            let start = Date(timeIntervalSince1970: 4_175)
            func result(_ offset: TimeInterval, slow: Bool = true) -> PingResult {
                .success(
                    hostID: host.id, latency: .milliseconds(slow ? 500 : 10),
                    timestamp: start.addingTimeInterval(offset)
                )
            }
            await engine.ingest(result(0), previousStatus: .healthy, currentStatus: .degraded)
            await engine.ingest(result(1), previousStatus: .degraded, currentStatus: .degraded)
            let candidateResult = result(2)
            let finished = XCTestExpectation(description: "First streak delivery finishes")
            let cleanupFinished = XCTestExpectation(description: "First streak delivery finishes after cleanup")
            let first = Task {
                await engine.ingest(candidateResult, previousStatus: .degraded, currentStatus: .degraded)
                finished.fulfill()
                cleanupFinished.fulfill()
            }
            defer { first.cancel() }
            addTeardownBlock {
                await center.releaseSchedule()
                let completion = await XCTWaiter.fulfillment(of: [cleanupFinished], timeout: 1)
                XCTAssertEqual(completion, .completed)
            }
            try await center.waitForScheduleStart()
            await engine.ingest(result(3), previousStatus: .degraded, currentStatus: .degraded)
            await engine.ingest(result(4), previousStatus: .degraded, currentStatus: .degraded)
            let sameStreakAttempts = await center.scheduleAttemptCount()
            XCTAssertEqual(sameStreakAttempts, 1, "extra samples from the pending streak are duplicates")

            await engine.ingest(result(5, slow: false), previousStatus: .degraded, currentStatus: .healthy)
            for offset in [6.0, 7.0, 8.0] {
                await engine.ingest(result(offset), previousStatus: .healthy, currentStatus: .degraded)
            }
            // Finish the new streak before the first schedule returns. No later
            // slow sample can reconstruct this already-qualified transition.
            await engine.ingest(result(9, slow: false), previousStatus: .degraded, currentStatus: .healthy)
            await center.releaseSchedule()
            guard await XCTWaiter.fulfillment(of: [finished], timeout: 1) == .completed else {
                throw ControlledNotificationError.scheduleStartTimedOut
            }
            let delivered = await center.recordedRequests()
            XCTAssertEqual(delivered.map(\.title), ["High latency on Test Host", "High latency on Test Host"])

            if cooldown > .zero {
                // The second delivery completed first at t=8. The older t=2
                // completion must not rewind that committed cooldown.
                for offset in [303.0, 304.0, 305.0] {
                    await engine.ingest(result(offset), previousStatus: .healthy, currentStatus: .degraded)
                }
                let beforeCurrentCooldown = await center.recordedRequests()
                XCTAssertEqual(beforeCurrentCooldown.count, 2)
                await engine.ingest(result(308), previousStatus: .degraded, currentStatus: .degraded)
                let atCurrentCooldown = await center.recordedRequests()
                XCTAssertEqual(atCurrentCooldown.count, 3)
            }
        }
    }

    func testRemovedAndReaddedHostDoesNotInheritInflightScheduleCooldown() async throws {
        let scenarios: [(name: String, removesHost: Bool, startsWithPeer: Bool, endsWithPeer: Bool, includesAllHosts: Bool)] = [
            ("removed and readded host", true, false, false, false),
            ("unchanged membership", false, false, false, false),
            ("unrelated host added", false, false, true, false),
            ("unrelated host removed", false, true, false, false),
            ("all-hosts scope enabled", false, false, false, true)
        ]
        for scenario in scenarios {
            let center = ControlledIOSNotificationCenter(authorization: .authorized, blockNextSchedule: true)
            addTeardownBlock { await center.releaseSchedule() }
            let host = makeHost()
            let peer = makeHost(name: "Unrelated Host")
            let engine = PingScopeIOSNotificationEngine(
                center: center,
                rules: NotificationRuleSet(cooldown: .seconds(300), alertTypes: [.hostDown]),
                hosts: [host] + (scenario.startsWithPeer ? [peer] : [])
            )
            let start = Date(timeIntervalSince1970: 4_200)
            let firstResult = failure(host: host, at: start)
            let finished = expectation(description: "Original scope notification finishes")
            let first = Task {
                await engine.ingest(firstResult, previousStatus: .healthy, currentStatus: .down)
                finished.fulfill()
            }
            defer { first.cancel() }
            try await center.waitForScheduleStart()

            if scenario.removesHost { await engine.update(hosts: [], includesAllHosts: false) }
            await engine.update(
                hosts: [host] + (scenario.endsWithPeer ? [peer] : []),
                includesAllHosts: scenario.includesAllHosts
            )
            await center.releaseSchedule()
            await fulfillment(of: [finished], timeout: 1)
            await engine.ingest(
                failure(host: host, at: start.addingTimeInterval(30)),
                previousStatus: .healthy,
                currentStatus: .down
            )
            let expected = scenario.removesHost ? 2 : 1
            let afterFreshTransition = await center.scheduleAttemptCount()
            XCTAssertEqual(afterFreshTransition, expected, "only removal invalidates the in-flight cooldown: \(scenario.name)")
            await engine.ingest(
                failure(host: host, at: start.addingTimeInterval(60)),
                previousStatus: .healthy,
                currentStatus: .down
            )
            let afterCommittedCooldown = await center.scheduleAttemptCount()
            XCTAssertEqual(afterCommittedCooldown, expected, "a delivery in the current host lifetime still commits cooldown: \(scenario.name)")
        }
    }

    func testMissingScheduleObservationTimesOutAndCleanupReleasesLateSchedule() async {
        let center = ControlledIOSNotificationCenter(authorization: .authorized, blockNextSchedule: true)
        addTeardownBlock { await center.releaseSchedule() }
        let observed = expectation(description: "Missing schedule observation times out")
        let observation = Task {
            defer { observed.fulfill() }
            do {
                try await center.waitForScheduleStart(timeout: .milliseconds(20))
                XCTFail("A missing schedule must time out")
            } catch ControlledNotificationError.scheduleStartTimedOut {
                // No notification has reached scheduling.
            } catch {
                XCTFail("Unexpected schedule observation error: \(error)")
            }
        }
        defer { observation.cancel() }
        await fulfillment(of: [observed], timeout: 1)

        await center.releaseSchedule()
        let finished = expectation(description: "Late schedule finishes after cleanup")
        let schedule = Task {
            defer { finished.fulfill() }
            do {
                try await center.schedule(.init(title: "Late", body: "Cleanup already released the gate"))
            } catch {
                XCTFail("Unexpected schedule error: \(error)")
            }
        }
        defer { schedule.cancel() }
        await fulfillment(of: [finished], timeout: 1)
    }

    private func makeHost(id: UUID = UUID(), name: String = "Test Host") -> HostConfig {
        HostConfig(id: id, displayName: name, address: "1.1.1.1")
    }

    private func failure(host: HostConfig, at date: Date) -> PingResult {
        .failure(hostID: host.id, reason: .timeout, timestamp: date)
    }
}

private actor RecordingIOSNotificationCenter: PingScopeIOSNotificationScheduling {
    private var authorization: PingScopeIOSNotificationAuthorization
    private let authorizationAfterRequest: PingScopeIOSNotificationAuthorization?
    private let requestAuthorizationResult: Bool
    private var recordedRequests: [PingScopeIOSNotificationRequest] = []
    private var requestCount = 0
    private var authorizationStatusCount = 0

    init(
        authorization: PingScopeIOSNotificationAuthorization,
        requestAuthorizationResult: Bool? = nil,
        authorizationAfterRequest: PingScopeIOSNotificationAuthorization? = nil
    ) {
        self.authorization = authorization
        self.requestAuthorizationResult = requestAuthorizationResult
            ?? (authorization == .authorized || authorization == .provisional)
        self.authorizationAfterRequest = authorizationAfterRequest
            ?? (requestAuthorizationResult == true ? .authorized : nil)
    }

    func authorizationStatus() async -> PingScopeIOSNotificationAuthorization {
        authorizationStatusCount += 1
        return authorization
    }

    func requestAuthorization() async -> Bool {
        requestCount += 1
        if let authorizationAfterRequest {
            authorization = authorizationAfterRequest
        }
        return requestAuthorizationResult
    }

    func schedule(_ request: PingScopeIOSNotificationRequest) async throws {
        recordedRequests.append(request)
    }

    func requests() -> [PingScopeIOSNotificationRequest] {
        recordedRequests
    }

    func authorizationRequestCount() -> Int {
        requestCount
    }

    func authorizationStatusCallCount() -> Int {
        authorizationStatusCount
    }

    func setAuthorization(_ authorization: PingScopeIOSNotificationAuthorization) {
        self.authorization = authorization
    }
}

private enum ControlledNotificationError: Error {
    case scheduleFailed
    case scheduleStartTimedOut
}

private actor ControlledIOSNotificationCenter: PingScopeIOSNotificationScheduling {
    private var authorization: PingScopeIOSNotificationAuthorization
    private var authorizationStatusCount = 0
    private var scheduleAttempts = 0
    private var requests: [PingScopeIOSNotificationRequest] = []
    private var failSchedules: Bool
    private var blockNextSchedule: Bool
    private var scheduleGate: CheckedContinuation<Void, Never>?

    init(
        authorization: PingScopeIOSNotificationAuthorization,
        failSchedules: Bool = false,
        blockNextSchedule: Bool = false
    ) {
        self.authorization = authorization
        self.failSchedules = failSchedules
        self.blockNextSchedule = blockNextSchedule
    }

    func authorizationStatus() async -> PingScopeIOSNotificationAuthorization {
        authorizationStatusCount += 1
        return authorization
    }

    func requestAuthorization() async -> Bool {
        true
    }

    func schedule(_ request: PingScopeIOSNotificationRequest) async throws {
        scheduleAttempts += 1
        if blockNextSchedule {
            blockNextSchedule = false
            await withCheckedContinuation { continuation in
                scheduleGate = continuation
            }
        }
        if failSchedules {
            throw ControlledNotificationError.scheduleFailed
        }
        requests.append(request)
    }

    func scheduleAttemptCount() -> Int {
        scheduleAttempts
    }

    func authorizationStatusCallCount() -> Int {
        authorizationStatusCount
    }

    func recordedRequests() -> [PingScopeIOSNotificationRequest] {
        requests
    }

    func setFailSchedules(_ value: Bool) {
        failSchedules = value
    }

    func waitForScheduleStart(timeout: Duration = .seconds(1)) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while scheduleAttempts == 0 {
            guard clock.now < deadline else { throw ControlledNotificationError.scheduleStartTimedOut }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    func releaseSchedule() {
        blockNextSchedule = false
        scheduleGate?.resume()
        scheduleGate = nil
    }
}
