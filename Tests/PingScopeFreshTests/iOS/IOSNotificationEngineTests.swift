import Foundation
import PingScopeCore
import PingScopeiOS
import XCTest

final class IOSNotificationEngineTests: XCTestCase {
    func testDuplicateHostIDsInNotificationInputKeepFirstName() {
        let host = makeHost()
        var duplicate = host
        duplicate.displayName = "Duplicate"
        let request = PingScopeIOSNotificationRequest(
            decision: .hostDown(hostID: host.id), hosts: [host, duplicate]
        )
        XCTAssertEqual(request.title, "\(host.displayName) is down")
    }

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
            .init(title: "Internet connection lost", body: "Failed probes reached your internet-loss threshold.")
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
        let clock = NotificationTestMonotonicClock()
        let engine = PingScopeIOSNotificationEngine(
            center: center,
            rules: NotificationRuleSet(cooldown: .seconds(300), alertTypes: [.hostDown]),
            hosts: [muted],
            monotonicNow: { clock.now }
        )
        let start = Date(timeIntervalSince1970: 1_000)

        await engine.ingest(failure(host: muted, at: start), previousStatus: .healthy, currentStatus: .down)
        var requests = await center.requests()
        XCTAssertTrue(requests.isEmpty)

        var enabled = muted
        enabled.notifications = .inherit
        await engine.update(hosts: [enabled], includesAllHosts: false)
        await engine.ingest(failure(host: enabled, at: start), previousStatus: .healthy, currentStatus: .down)
        // Jump the wall-clock timestamp far ahead without advancing the
        // injected monotonic clock: cooldown must still suppress.
        await engine.ingest(failure(host: enabled, at: start.addingTimeInterval(400)), previousStatus: .healthy, currentStatus: .down)
        let requestsDuringWallJump = await center.requests()
        XCTAssertEqual(requestsDuringWallJump.map(\.title), ["Test Host is down"])
        clock.advance(by: .seconds(300))
        await engine.ingest(failure(host: enabled, at: start.addingTimeInterval(400)), previousStatus: .healthy, currentStatus: .down)

        requests = await center.requests()
        XCTAssertEqual(requests.map(\.title), ["Test Host is down", "Test Host is down"])
    }

    func testDownWhileAwaitingConsentIsDeliveredOnceIfStillDownAfterGrant() async {
        let host = makeHost()
        for interruption in ["none", "denial", "recovery", "scope change", "unrelated edit", "endpoint change", "mute"] {
            let center = RecordingIOSNotificationCenter(authorization: .notDetermined)
            let engine = PingScopeIOSNotificationEngine(
                center: center, rules: NotificationRuleSet(cooldown: .zero, alertTypes: [.hostDown]), hosts: [host]
            )
            await engine.ingest(failure(host: host, at: Date()), previousStatus: .healthy, currentStatus: .down)
            switch interruption {
            case "denial":
                await center.setAuthorization(.denied)
                await engine.refreshAuthorization()
            case "recovery":
                await engine.ingest(
                    .success(hostID: host.id, latency: .milliseconds(10)), previousStatus: .down, currentStatus: .healthy
                )
            case "unrelated edit":
                await engine.update(hosts: [host, makeHost(name: "Other")], includesAllHosts: true)
            case "endpoint change", "mute":
                var edited = host
                if interruption == "mute" {
                    edited.notifications = .muted
                } else {
                    edited.address = "changed.example"
                }
                await engine.update(hosts: [edited], includesAllHosts: false)
                await engine.update(hosts: [host], includesAllHosts: false)
            case "scope change":
                await engine.update(hosts: [], includesAllHosts: false)
                await engine.update(hosts: [host], includesAllHosts: false)
            default: break
            }
            let before = await center.requests()
            XCTAssertTrue(before.isEmpty)
            await center.setAuthorization(.authorized)
            await engine.refreshAuthorization()
            for _ in 0..<2 {
                await engine.ingest(failure(host: host, at: Date()), previousStatus: .down, currentStatus: .down)
            }
            let after = await center.requests()
            XCTAssertEqual(after.map(\.title), ["none", "unrelated edit"].contains(interruption) ? ["Test Host is down"] : [], interruption)
        }
    }

    func testRecoveryImmediatelyAfterConsentDoesNotAnnounceAnUnreportedOutage() async {
        let host = makeHost()
        let center = RecordingIOSNotificationCenter(authorization: .notDetermined)
        let engine = PingScopeIOSNotificationEngine(center: center, hosts: [host])
        await engine.ingest(failure(host: host, at: Date()), previousStatus: .healthy, currentStatus: .down)
        await center.setAuthorization(.authorized)
        await engine.refreshAuthorization()
        await engine.ingest(.success(hostID: host.id, latency: .milliseconds(5)), previousStatus: .down, currentStatus: .healthy)
        let requests = await center.requests()
        XCTAssertTrue(requests.isEmpty)
    }

    func testDeferredHostDownSurvivesScheduleFailureAndAnnouncesOnlyOnce() async {
        let host = makeHost()
        let center = ControlledIOSNotificationCenter(authorization: .notDetermined, failSchedules: true)
        let engine = PingScopeIOSNotificationEngine(
            center: center, rules: NotificationRuleSet(cooldown: .zero), hosts: [host]
        )
        await engine.ingest(failure(host: host, at: Date()), previousStatus: .healthy, currentStatus: .down)
        await center.setAuthorization(.authorized)
        await engine.refreshAuthorization()
        await engine.ingest(failure(host: host, at: Date()), previousStatus: .down, currentStatus: .down)
        await center.setFailSchedules(false)
        for _ in 0..<2 {
            await engine.ingest(failure(host: host, at: Date()), previousStatus: .down, currentStatus: .down)
        }
        await engine.ingest(.success(hostID: host.id, latency: .milliseconds(5)), previousStatus: .down, currentStatus: .healthy)
        let requests = await center.recordedRequests()
        XCTAssertEqual(requests.map(\.title), ["Test Host is down", "Test Host recovered"])
    }

    func testDeferredOutageDoesNotRepeatWhileWaitingForLateConfirmation() async {
        let host = makeHost()
        let center = ControlledIOSNotificationCenter(authorization: .notDetermined, blockNextSchedule: true)
        let clock = NotificationTestMonotonicClock()
        let engine = PingScopeIOSNotificationEngine(
            center: center, rules: NotificationRuleSet(cooldown: .seconds(300)), hosts: [host],
            scheduleTimeout: .milliseconds(50), monotonicNow: { clock.now }
        )
        await engine.ingest(failure(host: host, at: Date()), previousStatus: .healthy, currentStatus: .down)
        await center.setAuthorization(.authorized)
        await engine.refreshAuthorization()
        for _ in 0..<2 {
            await engine.ingest(failure(host: host, at: Date()), previousStatus: .down, currentStatus: .down)
        }
        let attempts = await center.scheduleAttemptCount()
        XCTAssertEqual(attempts, 1)
        let confirmation = expectation(description: "late host-down delivery recorded")
        clock.observeNextRead { confirmation.fulfill() }
        await center.releaseSchedule()
        await fulfillment(of: [confirmation], timeout: 2)
        clock.advance(by: .seconds(301))
        await engine.ingest(failure(host: host, at: Date()), previousStatus: .down, currentStatus: .down)
        await engine.ingest(.success(hostID: host.id, latency: .milliseconds(5)), previousStatus: .down, currentStatus: .healthy)
        let requests = await center.recordedRequests()
        XCTAssertEqual(requests.map(\.title), ["Test Host is down", "Test Host recovered"])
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

    func testUnansweredSettingsLookupReturnsUnknownAndNextLookupCanRecover() async {
        let unavailable = await PingScopeIOSNotificationAuthorization.lookup(timeout: .milliseconds(20)) { _ in }
        XCTAssertEqual(unavailable, .unknown)
        let granted = await PingScopeIOSNotificationAuthorization.lookup { reply in reply(.authorized) }
        XCTAssertEqual(granted, .authorized)
    }

    func testCancelledSettingsLookupDoesNotWaitForSystemReply() async {
        let started = AsyncFirstResult<Bool>()
        let lookup = Task {
            await PingScopeIOSNotificationAuthorization.lookup(timeout: .seconds(30)) { _ in
                Task { await started.finish(true) }
            }
        }
        _ = try? await started.value()
        lookup.cancel()
        let status = await lookup.value
        XCTAssertEqual(status, .unknown)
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

    func testConsentRecheckAfterTimeoutOnlyPromptsForConfirmedUndecidedStatus() async {
        for next in [PingScopeIOSNotificationAuthorization.notDetermined, .unknown, .denied, .authorized, .provisional] {
            let center = RecordingIOSNotificationCenter(authorization: .unknown, requestAuthorizationResult: true)
            let engine = PingScopeIOSNotificationEngine(center: center)
            let initial = await engine.refreshAuthorization()
            XCTAssertTrue(initial.needsConsentCheck)
            await center.setAuthorization(next)
            let resolved = await engine.requestAuthorizationStatusIfNeeded()
            let prompts = await center.authorizationRequestCount()
            let lookups = await center.authorizationStatusCallCount()
            let prompted = next == .notDetermined
            XCTAssertEqual(prompts, prompted ? 1 : 0)
            XCTAssertEqual(lookups, prompted ? 3 : 2)
            XCTAssertEqual(resolved, prompted ? .authorized : next)
            XCTAssertEqual(resolved.needsConsentCheck, resolved == .unknown)
        }
    }

    func testConfirmedGrantSurvivesMissingReplyButRechecksAndHonorsDenial() async {
        let center = RecordingIOSNotificationCenter(
            authorization: .notDetermined, requestAuthorizationResult: true, authorizationAfterRequest: .unknown
        )
        let host = makeHost()
        let clock = NotificationTestMonotonicClock()
        let engine = PingScopeIOSNotificationEngine(
            center: center, rules: NotificationRuleSet(cooldown: .zero, alertTypes: [.hostDown]),
            hosts: [host], monotonicNow: { clock.now }
        )
        let status = await engine.requestAuthorizationStatusIfNeeded()
        XCTAssertEqual(status, .authorized)
        let foreground = await engine.refreshAuthorization()
        XCTAssertEqual(foreground, .authorized)
        for (offset, reply) in [PingScopeIOSNotificationAuthorization.unknown, .notDetermined, .denied].enumerated() {
            await center.setAuthorization(reply)
            clock.advance(by: .seconds(30))
            await engine.ingest(
                failure(host: host, at: Date(timeIntervalSince1970: Double(offset))),
                previousStatus: .healthy, currentStatus: .down
            )
            let attempts = await center.requests()
            XCTAssertEqual(attempts.count, min(offset + 1, 2))
        }
        let lookups = await center.authorizationStatusCallCount()
        XCTAssertEqual(lookups, 6)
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

    func testUnavailableAuthorizationRetriesWithoutQueryingOnEverySample() async {
        let center = RecordingIOSNotificationCenter(authorization: .unknown)
        let host = makeHost()
        let clock = NotificationTestMonotonicClock()
        let engine = PingScopeIOSNotificationEngine(
            center: center,
            rules: NotificationRuleSet(cooldown: .zero, alertTypes: [.hostDown]),
            hosts: [host],
            monotonicNow: { clock.now }
        )
        let initial = await engine.refreshAuthorization()
        XCTAssertEqual(initial, .unknown)
        await center.setAuthorization(.authorized)
        await engine.ingest(failure(host: host, at: Date()), previousStatus: .healthy, currentStatus: .down)
        let initialCount = await center.authorizationStatusCallCount()
        let suppressed = await center.requests()
        XCTAssertEqual(initialCount, 1)
        XCTAssertTrue(suppressed.isEmpty)
        clock.advance(by: .seconds(30))
        await engine.ingest(failure(host: host, at: Date()), previousStatus: .down, currentStatus: .down)
        await engine.ingest(failure(host: host, at: Date()), previousStatus: .down, currentStatus: .down)
        let finalCount = await center.authorizationStatusCallCount()
        let delivered = await center.requests()
        XCTAssertEqual(finalCount, 2)
        XCTAssertEqual(delivered.count, 1)
    }

    func testLateAuthorizationLookupCannotUndoANewerRefresh() async throws {
        for (older, newer) in [
            (PingScopeIOSNotificationAuthorization.unknown, PingScopeIOSNotificationAuthorization.authorized),
            (.notDetermined, .authorized),
            (.authorized, .denied)
        ] {
            let center = RecordingIOSNotificationCenter(authorization: newer)
            let first = AsyncFirstResult<PingScopeIOSNotificationAuthorization>()
            let started = AsyncFirstResult<Bool>()
            await center.delayNextLookup(started: started, result: first)
            let host = makeHost()
            let engine = PingScopeIOSNotificationEngine(
                center: center,
                rules: NotificationRuleSet(cooldown: .zero, alertTypes: [.hostDown]),
                hosts: [host]
            )
            let delayed = Task { await engine.refreshAuthorization() }
            _ = try await started.value()
            let latest = await engine.refreshAuthorization()
            XCTAssertEqual(latest, newer)
            await first.finish(older)
            let resolved = await delayed.value
            XCTAssertEqual(resolved, newer)
            await engine.ingest(failure(host: host, at: Date()), previousStatus: .healthy, currentStatus: .down)
            let requests = await center.requests()
            XCTAssertEqual(requests.count, newer == .authorized ? 1 : 0)
        }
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

    func testLateInternetLossAcknowledgementCoalescesSamplesAndStartsCooldownAtAcceptance() async {
        let center = ControlledIOSNotificationCenter(authorization: .authorized, blockNextSchedule: true)
        let clock = NotificationTestMonotonicClock()
        let host = makeHost()
        let engine = PingScopeIOSNotificationEngine(
            center: center, rules: NotificationRuleSet(cooldown: .seconds(300), alertTypes: [.internetLoss]),
            hosts: [host], includesAllHosts: true, scheduleTimeout: .milliseconds(50), monotonicNow: { clock.now }
        )
        let sample = failure(host: host, at: Date())
        await engine.ingest(sample, previousStatus: .healthy, currentStatus: .down)
        clock.advance(by: .seconds(200))
        await engine.ingest(failure(host: host, at: Date()), previousStatus: .down, currentStatus: .down)
        let pending = await center.scheduleAttemptCount()
        XCTAssertEqual(pending, 1)
        let confirmation = expectation(description: "late internet-loss delivery recorded")
        clock.observeNextRead { confirmation.fulfill() }
        await center.releaseSchedule()
        await fulfillment(of: [confirmation], timeout: 2)
        clock.advance(by: .seconds(100))
        await engine.ingest(failure(host: host, at: Date()), previousStatus: .down, currentStatus: .down)
        let duringCooldown = await center.scheduleAttemptCount()
        XCTAssertEqual(duringCooldown, 1)
        clock.advance(by: .seconds(200))
        await engine.ingest(failure(host: host, at: Date()), previousStatus: .down, currentStatus: .down)
        let afterCooldown = await center.scheduleAttemptCount()
        XCTAssertEqual(afterCooldown, 2)
    }

    func testStalledNetworkChangeReturnsAndCoalescesOnlyUntilTheCooldownExpires() async {
        let center = ControlledIOSNotificationCenter(authorization: .authorized, blockNextSchedule: true)
        let clock = NotificationTestMonotonicClock()
        let engine = PingScopeIOSNotificationEngine(
            center: center, rules: NotificationRuleSet(cooldown: .seconds(300), alertTypes: [.networkChange]),
            scheduleTimeout: .milliseconds(50), monotonicNow: { clock.now }
        )
        let finished = expectation(description: "second event returned while the first add was still suspended")
        let delivery = Task {
            await engine.evaluateNetworkChange(previousGateway: "a", currentGateway: "b")
            await engine.evaluateNetworkChange(previousGateway: "b", currentGateway: "c")
            finished.fulfill()
        }
        await fulfillment(of: [finished], timeout: 2)
        let blocked = await center.scheduleAttemptCount()
        XCTAssertEqual(blocked, 1)
        clock.advance(by: .seconds(300))
        await engine.evaluateNetworkChange(previousGateway: "c", currentGateway: "d")
        let attempts = await center.scheduleAttemptCount()
        let delivered = await center.recordedRequests()
        XCTAssertEqual(attempts, 2)
        XCTAssertEqual(delivered.count, 1)
        await center.releaseSchedule()
        await delivery.value
    }

    func testLateNetworkChangeAcknowledgementStartsCooldownAtAcceptance() async {
        let center = ControlledIOSNotificationCenter(authorization: .authorized, blockNextSchedule: true)
        let clock = NotificationTestMonotonicClock()
        let engine = PingScopeIOSNotificationEngine(
            center: center, rules: NotificationRuleSet(cooldown: .seconds(300), alertTypes: [.networkChange]),
            scheduleTimeout: .milliseconds(50), monotonicNow: { clock.now }
        )
        await engine.evaluateNetworkChange(previousGateway: "a", currentGateway: "b")
        clock.advance(by: .seconds(200))
        let confirmation = expectation(description: "late delivery recorded the current monotonic time")
        clock.observeNextRead { confirmation.fulfill() }
        await center.releaseSchedule()
        await fulfillment(of: [confirmation], timeout: 2)
        clock.advance(by: .seconds(100))
        await engine.evaluateNetworkChange(previousGateway: "b", currentGateway: "c")
        let duringCooldown = await center.scheduleAttemptCount()
        XCTAssertEqual(duringCooldown, 1)
        clock.advance(by: .seconds(200))
        await engine.evaluateNetworkChange(previousGateway: "c", currentGateway: "d")
        let afterCooldown = await center.scheduleAttemptCount()
        XCTAssertEqual(afterCooldown, 2)
    }

    func testNetworkChangeScheduleFailureLeavesCooldownAvailable() async {
        let center = ControlledIOSNotificationCenter(authorization: .authorized, failSchedules: true)
        let engine = PingScopeIOSNotificationEngine(
            center: center, rules: NotificationRuleSet(cooldown: .seconds(300), alertTypes: [.networkChange])
        )
        await engine.evaluateNetworkChange(previousGateway: "a", currentGateway: "b")
        await center.setFailSchedules(false)
        await engine.evaluateNetworkChange(previousGateway: "b", currentGateway: "c")
        await engine.evaluateNetworkChange(previousGateway: "c", currentGateway: "d")
        let attempts = await center.scheduleAttemptCount()
        let delivered = await center.recordedRequests()
        XCTAssertEqual(attempts, 2)
        XCTAssertEqual(delivered.count, 1)
    }

    func testRecoveryWaitsForLateDeliveryOfTheSameOutage() async {
        for pendingConsent in [false, true] {
            let host = makeHost()
            let center = ControlledIOSNotificationCenter(
                authorization: pendingConsent ? .notDetermined : .authorized, blockNextSchedule: true
            )
            let engine = PingScopeIOSNotificationEngine(
                center: center, hosts: [host], scheduleTimeout: .milliseconds(50)
            )
            await engine.ingest(failure(host: host, at: Date()), previousStatus: .healthy, currentStatus: .down)
            if pendingConsent {
                await center.setAuthorization(.authorized)
                await engine.refreshAuthorization()
            }
            await engine.ingest(failure(host: host, at: Date()), previousStatus: .down, currentStatus: .down)
            for prior in [HealthStatus.down, .healthy] {
                await engine.ingest(
                    .success(hostID: host.id, latency: .milliseconds(5)), previousStatus: prior, currentStatus: .healthy
                )
            }
            let before = await center.scheduleAttemptCount()
            XCTAssertEqual(before, 1)
            await center.releaseSchedule()
            let paired = await center.waitForScheduleAttemptCount(2)
            XCTAssertTrue(paired)
            let requests = await center.recordedRequests()
            XCTAssertEqual(requests.map(\.title), ["Test Host is down", "Test Host recovered"])
        }
    }

    func testRecurrentOutageSharesUnconfirmedDeliveryEvenWithRecoveryDisabled() async {
        for recovery in [true, false] {
            let host = makeHost()
            let center = ControlledIOSNotificationCenter(authorization: .authorized, blockNextSchedule: true)
            var rules = NotificationRuleSet(cooldown: .seconds(300))
            rules.notifyOnRecovery = recovery
            let engine = PingScopeIOSNotificationEngine(
                center: center, rules: rules, hosts: [host], scheduleTimeout: .milliseconds(50)
            )
            await engine.ingest(failure(host: host, at: Date()), previousStatus: .healthy, currentStatus: .down)
            await engine.ingest(.success(hostID: host.id, latency: .milliseconds(3)), previousStatus: .down, currentStatus: .healthy)
            await engine.ingest(failure(host: host, at: Date()), previousStatus: .healthy, currentStatus: .down)
            let attempts = await center.scheduleAttemptCount()
            await center.releaseSchedule()
            XCTAssertEqual(attempts, 1)
        }
    }

    func testFailedHostDownDoesNotSendRecoveryWithoutAnOutage() async {
        let host = makeHost()
        let center = ControlledIOSNotificationCenter(authorization: .authorized, failSchedules: true)
        let engine = PingScopeIOSNotificationEngine(center: center, hosts: [host])
        await engine.ingest(failure(host: host, at: Date()), previousStatus: .healthy, currentStatus: .down)
        await center.setFailSchedules(false)
        await engine.ingest(.success(hostID: host.id, latency: .milliseconds(5)), previousStatus: .down, currentStatus: .healthy)
        let requests = await center.recordedRequests()
        XCTAssertTrue(requests.isEmpty)
    }

    func testTimedOutHostDownCanRetryAfterCooldownWithoutDuplicateRecovery() async {
        let host = makeHost()
        let clock = NotificationTestMonotonicClock()
        let center = ControlledIOSNotificationCenter(authorization: .authorized, blockNextSchedule: true)
        let engine = PingScopeIOSNotificationEngine(
            center: center, rules: NotificationRuleSet(cooldown: .seconds(30)), hosts: [host],
            scheduleTimeout: .milliseconds(50), monotonicNow: { clock.now }
        )
        await engine.ingest(failure(host: host, at: Date()), previousStatus: .healthy, currentStatus: .down)
        await engine.ingest(failure(host: host, at: Date()), previousStatus: .down, currentStatus: .down)
        let before = await center.scheduleAttemptCount()
        XCTAssertEqual(before, 1)
        clock.advance(by: .seconds(31))
        await engine.ingest(failure(host: host, at: Date()), previousStatus: .down, currentStatus: .down)
        await engine.ingest(.success(hostID: host.id, latency: .milliseconds(5)), previousStatus: .down, currentStatus: .healthy)
        let requests = await center.recordedRequests()
        await center.releaseSchedule()
        XCTAssertEqual(requests.map(\.title), ["Test Host is down", "Test Host recovered"])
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

        // The real observer sees a continuing outage after the first attempt.
        await center.setFailSchedules(false)
        await engine.ingest(
            failure(host: host, at: start.addingTimeInterval(30)),
            previousStatus: .down,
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

    func testRetargetedHostDoesNotInheritPendingLatencyCooldown() async throws {
        let host = makeHost()
        let center = ControlledIOSNotificationCenter(authorization: .authorized, blockNextSchedule: true)
        addTeardownBlock { await center.releaseSchedule() }
        let engine = PingScopeIOSNotificationEngine(
            center: center,
            rules: NotificationRuleSet(
                cooldown: .seconds(300), alertTypes: [.highLatency],
                latencyThreshold: .milliseconds(100), highLatencyConsecutiveSamples: 1
            ),
            hosts: [host]
        )
        let first = Task {
            await engine.ingest(
                .success(hostID: host.id, latency: .milliseconds(500)),
                previousStatus: .healthy, currentStatus: .degraded
            )
        }
        defer { first.cancel() }
        try await center.waitForScheduleStart()
        var changed = host
        changed.address = "new.example"
        await engine.update(hosts: [changed], includesAllHosts: false)
        await center.releaseSchedule()
        await first.value
        await engine.ingest(
            .success(hostID: host.id, latency: .milliseconds(501)),
            previousStatus: .healthy, currentStatus: .degraded
        )
        let attempts = await center.scheduleAttemptCount()
        XCTAssertEqual(attempts, 2)
    }

    func testLateHighLatencyAcceptanceCoalescesOngoingStreak() async throws {
        let host = makeHost()
        let center = ControlledIOSNotificationCenter(authorization: .authorized, blockNextSchedule: true)
        let clock = NotificationTestMonotonicClock()
        let engine = PingScopeIOSNotificationEngine(
            center: center,
            rules: NotificationRuleSet(
                cooldown: .seconds(300), alertTypes: [.highLatency],
                latencyThreshold: .milliseconds(100), highLatencyConsecutiveSamples: 1
            ),
            hosts: [host], scheduleTimeout: .milliseconds(50), monotonicNow: { clock.now }
        )
        func slow() -> PingResult { .success(hostID: host.id, latency: .milliseconds(500)) }
        await engine.ingest(slow(), previousStatus: .healthy, currentStatus: .degraded)
        clock.advance(by: .seconds(200))
        await engine.ingest(slow(), previousStatus: .degraded, currentStatus: .degraded)
        let attempts = await center.scheduleAttemptCount()
        XCTAssertEqual(attempts, 1)
        await center.releaseSchedule()
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while await center.recordedRequests().isEmpty, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        await engine.ingest(slow(), previousStatus: .degraded, currentStatus: .degraded)
        let requests = await center.recordedRequests()
        XCTAssertEqual(requests.count, 1)
    }

    func testFailedAggregateStillFallsBackWhenSameHostRemainsDown() async {
        let host = makeHost()
        let center = ControlledIOSNotificationCenter(authorization: .authorized, failSchedules: true, blockNextSchedule: true)
        let engine = PingScopeIOSNotificationEngine(
            center: center, rules: NotificationRuleSet(alertTypes: [.internetLoss, .hostDown]),
            hosts: [host], includesAllHosts: true
        )
        let initial = failure(host: host, at: Date())
        let first = Task { await engine.ingest(initial, previousStatus: .healthy, currentStatus: .down) }
        guard await center.waitForScheduleAttemptCount(1) else {
            await center.releaseSchedule()
            first.cancel()
            return XCTFail("missing aggregate attempt")
        }
        await center.setFailSchedules(false)
        await engine.ingest(failure(host: host, at: Date()), previousStatus: .down, currentStatus: .down)
        await center.releaseSchedule()
        await first.value
        let requests = await center.recordedRequests()
        XCTAssertEqual(requests.map(\.title), ["Test Host is down"])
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
            let clock = NotificationTestMonotonicClock()
            let engine = PingScopeIOSNotificationEngine(
                center: center,
                rules: NotificationRuleSet(
                    cooldown: cooldown, alertTypes: [.highLatency],
                    latencyThreshold: .milliseconds(100), highLatencyConsecutiveSamples: 3
                ),
                hosts: [host],
                monotonicNow: { clock.now }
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
            clock.advance(by: .seconds(6))
            await center.releaseSchedule()
            guard await XCTWaiter.fulfillment(of: [finished], timeout: 1) == .completed else {
                throw ControlledNotificationError.scheduleStartTimedOut
            }
            let delivered = await center.recordedRequests()
            XCTAssertEqual(delivered.map(\.title), ["High latency on Test Host", "High latency on Test Host"])

            if cooldown > .zero {
                // The older streak completed last, six seconds after the
                // newer one. Its sample timestamp cannot rewind the cooldown.
                clock.advance(by: .seconds(297))
                for offset in [303.0, 304.0, 305.0] {
                    await engine.ingest(result(offset), previousStatus: .healthy, currentStatus: .degraded)
                }
                let beforeCurrentCooldown = await center.recordedRequests()
                XCTAssertEqual(beforeCurrentCooldown.count, 2)
                clock.advance(by: .seconds(3))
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

    func testMembershipChangeDuringInternetLossAttemptRejectsStaleHostDownCandidate() async throws {
        let center = ControlledIOSNotificationCenter(
            authorization: .authorized,
            failSchedules: true,
            blockNextSchedule: true
        )
        let measurable = makeHost(id: UUID(), name: "Measurable")
        let future = HostConfig(id: UUID(), displayName: "Future", address: "future.example", method: .tcp, port: 443)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(future)) as? [String: Any])
        object["method"] = "quic"
        let foreign = try JSONDecoder().decode(
            HostConfig.self,
            from: JSONSerialization.data(withJSONObject: object)
        )
        let engine = PingScopeIOSNotificationEngine(
            center: center,
            rules: NotificationRuleSet(
                cooldown: .zero,
                alertTypes: [.internetLoss, .hostDown],
                latencyThreshold: .milliseconds(250)
            ),
            hosts: [measurable, foreign],
            includesAllHosts: true
        )
        let firstResult = failure(host: measurable, at: Date(timeIntervalSince1970: 3_100))
        let first = Task {
            await engine.ingest(
                firstResult,
                previousStatus: .healthy,
                currentStatus: .down
            )
        }
        let started = await center.waitForScheduleAttemptCount(1)
        guard started else {
            await center.releaseSchedule()
            first.cancel()
            return XCTFail("internet-loss schedule did not start")
        }
        await engine.update(hosts: [], includesAllHosts: false)
        await engine.update(hosts: [measurable, foreign], includesAllHosts: true)
        await center.releaseSchedule()
        await first.value

        let attempts = await center.scheduleAttemptCount()
        XCTAssertEqual(
            attempts,
            1,
            "a host-down candidate from a retired membership generation must not schedule"
        )
    }

    func testConcurrentOutageDoesNotDiscardAnotherHostTransition() async {
        let center = ControlledIOSNotificationCenter(authorization: .authorized)
        let a = makeHost(name: "First")
        let b = makeHost(name: "Second")
        let engine = PingScopeIOSNotificationEngine(
            center: center,
            rules: NotificationRuleSet(cooldown: .seconds(60), alertTypes: [.internetLoss, .hostDown]),
            hosts: [a, b],
            includesAllHosts: true
        )
        let start = Date(timeIntervalSince1970: 3_000)
        // B has a failed probe but has not crossed its host-down threshold yet.
        await engine.ingest(failure(host: b, at: start), previousStatus: .healthy, currentStatus: .degraded)
        await center.armBlockingFailure()
        let result = failure(host: a, at: start.addingTimeInterval(1))
        let first = Task {
            await engine.ingest(result, previousStatus: .healthy, currentStatus: .down)
        }
        guard await center.waitForScheduleAttemptCount(1) else {
            await center.releaseSchedule()
            first.cancel()
            return XCTFail("The internet-loss request never started")
        }
        await center.setFailSchedules(false)
        await engine.ingest(
            failure(host: b, at: start.addingTimeInterval(2)),
            previousStatus: .degraded,
            currentStatus: .down
        )
        await center.releaseSchedule()
        await first.value

        let requests = await center.recordedRequests()
        XCTAssertEqual(requests.map(\.title).sorted(), ["First is down", "Second is down"])
        let attempts = await center.attemptedRequestTitlesSnapshot()
        XCTAssertEqual(attempts.filter { $0 == "Internet connection lost" }.count, 1)
    }

    func testFailedInternetLossScheduleFallsThroughToHostDownCandidate() async throws {
        let center = ControlledIOSNotificationCenter(authorization: .authorized, failSchedules: true)
        let measurable = makeHost(id: UUID(), name: "Measurable")
        let future = HostConfig(id: UUID(), displayName: "Future", address: "future.example", method: .tcp, port: 443)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(future)) as? [String: Any])
        object["method"] = "quic"
        let foreign = try JSONDecoder().decode(
            HostConfig.self,
            from: JSONSerialization.data(withJSONObject: object)
        )
        let engine = PingScopeIOSNotificationEngine(
            center: center,
            rules: NotificationRuleSet(
                cooldown: .zero,
                alertTypes: [.internetLoss, .hostDown],
                latencyThreshold: .milliseconds(250)
            ),
            hosts: [measurable, foreign],
            includesAllHosts: true
        )

        await engine.ingest(
            failure(host: measurable, at: Date(timeIntervalSince1970: 3_000)),
            previousStatus: .healthy,
            currentStatus: .down
        )

        let attempts = await center.scheduleAttemptCount()
        XCTAssertEqual(
            attempts,
            2,
            "a failed internet-loss request must fall through to the host-down request"
        )
        let attemptedTitles = await center.attemptedRequestTitlesSnapshot()
        XCTAssertEqual(attemptedTitles, ["Internet connection lost", "Measurable is down"])
        let recorded = await center.recordedRequests()
        XCTAssertTrue(recorded.isEmpty)
    }

    func testMutingHostDuringInternetLossAttemptSuppressesHostDownFallback() async throws {
        let center = ControlledIOSNotificationCenter(
            authorization: .authorized,
            failSchedules: true,
            blockNextSchedule: true
        )
        let measurable = makeHost(id: UUID(), name: "Measurable")
        let future = HostConfig(id: UUID(), displayName: "Future", address: "future.example", method: .tcp, port: 443)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(future)) as? [String: Any])
        object["method"] = "quic"
        let foreign = try JSONDecoder().decode(
            HostConfig.self,
            from: JSONSerialization.data(withJSONObject: object)
        )
        let engine = PingScopeIOSNotificationEngine(
            center: center,
            rules: NotificationRuleSet(
                cooldown: .zero,
                alertTypes: [.internetLoss, .hostDown],
                latencyThreshold: .milliseconds(250)
            ),
            hosts: [measurable, foreign],
            includesAllHosts: true
        )
        let result = failure(host: measurable, at: Date(timeIntervalSince1970: 3_200))
        let first = Task {
            await engine.ingest(result, previousStatus: .healthy, currentStatus: .down)
        }
        let started = await center.waitForScheduleAttemptCount(1)
        guard started else {
            await center.releaseSchedule()
            first.cancel()
            return XCTFail("internet-loss schedule did not start")
        }
        var muted = measurable
        muted.notifications = .muted
        await engine.update(hosts: [muted, foreign], includesAllHosts: true)
        await center.releaseSchedule()
        await first.value

        let attempts = await center.scheduleAttemptCount()
        XCTAssertEqual(attempts, 1, "a host muted during the await must not receive the host-down fallback")
    }

    func testDisablingHostDownRulesDuringInternetLossAttemptSuppressesFallback() async throws {
        let center = ControlledIOSNotificationCenter(
            authorization: .authorized,
            failSchedules: true,
            blockNextSchedule: true
        )
        let measurable = makeHost(id: UUID(), name: "Measurable")
        let future = HostConfig(id: UUID(), displayName: "Future", address: "future.example", method: .tcp, port: 443)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(future)) as? [String: Any])
        object["method"] = "quic"
        let foreign = try JSONDecoder().decode(
            HostConfig.self,
            from: JSONSerialization.data(withJSONObject: object)
        )
        let engine = PingScopeIOSNotificationEngine(
            center: center,
            rules: NotificationRuleSet(
                cooldown: .zero,
                alertTypes: [.internetLoss, .hostDown],
                latencyThreshold: .milliseconds(250)
            ),
            hosts: [measurable, foreign],
            includesAllHosts: true
        )
        let result = failure(host: measurable, at: Date(timeIntervalSince1970: 3_300))
        let first = Task {
            await engine.ingest(result, previousStatus: .healthy, currentStatus: .down)
        }
        let started = await center.waitForScheduleAttemptCount(1)
        guard started else {
            await center.releaseSchedule()
            first.cancel()
            return XCTFail("internet-loss schedule did not start")
        }
        await engine.update(rules: NotificationRuleSet(
            cooldown: .zero,
            alertTypes: [.internetLoss],
            latencyThreshold: .milliseconds(250)
        ))
        await center.releaseSchedule()
        await first.value

        let attempts = await center.scheduleAttemptCount()
        XCTAssertEqual(attempts, 1, "host-down removed during the await must not schedule fallback")
    }

    func testDisablingRecoveryRuleDuringInternetLossAttemptSuppressesRecoveryFallback() async throws {
        let center = ControlledIOSNotificationCenter(
            authorization: .authorized,
            failSchedules: true,
            blockNextSchedule: true
        )
        let host = makeHost()
        let engine = PingScopeIOSNotificationEngine(
            center: center,
            rules: NotificationRuleSet(
                cooldown: .zero,
                alertTypes: [.internetLoss, .recovered],
                notifyOnRecovery: true
            ),
            hosts: [host],
            includesAllHosts: true
        )
        let result = failure(host: host, at: Date(timeIntervalSince1970: 3_400))
        let first = Task {
            await engine.ingest(result, previousStatus: .down, currentStatus: .degraded)
        }
        let started = await center.waitForScheduleAttemptCount(1)
        guard started else {
            await center.releaseSchedule()
            first.cancel()
            return XCTFail("internet-loss schedule did not start")
        }
        await engine.update(rules: NotificationRuleSet(
            cooldown: .zero,
            alertTypes: [.internetLoss, .recovered],
            notifyOnRecovery: false
        ))
        await center.releaseSchedule()
        await first.value

        let attempts = await center.scheduleAttemptCount()
        XCTAssertEqual(
            attempts,
            1,
            "a recovery preference disabled during the await must suppress the recovery fallback"
        )
        let recorded = await center.recordedRequests()
        XCTAssertTrue(recorded.isEmpty)
    }

    func testStaleHostDownCandidateRechecksCooldownAfterFailedInternetLossAwait() async throws {
        let center = ControlledIOSNotificationCenter(authorization: .authorized)
        let clock = NotificationTestMonotonicClock()
        let host = makeHost()
        let engine = PingScopeIOSNotificationEngine(
            center: center,
            rules: NotificationRuleSet(
                cooldown: .seconds(10),
                alertTypes: [.hostDown, .internetLoss]
            ),
            hosts: [host],
            includesAllHosts: false,
            monotonicNow: { clock.now }
        )
        let start = Date(timeIntervalSince1970: 3_450)
        await engine.ingest(
            failure(host: host, at: start),
            previousStatus: .healthy,
            currentStatus: .down
        )
        var recorded = await center.recordedRequests()
        XCTAssertEqual(recorded.map(\.title), ["Test Host is down"])
        clock.advance(by: .seconds(10))
        await engine.update(hosts: [host], includesAllHosts: true)
        await center.armBlockingFailure()

        let originalResult = failure(host: host, at: start.addingTimeInterval(1))
        let engineForTask = engine
        let first = Task {
            await engineForTask.ingest(
                originalResult,
                previousStatus: .healthy,
                currentStatus: .down
            )
        }
        let started = await center.waitForScheduleAttemptCount(2, timeout: .seconds(1))
        guard started else {
            await center.releaseSchedule()
            first.cancel()
            return XCTFail("internet-loss schedule did not start")
        }
        // Raising the cooldown while the outage request is suspended must
        // suppress the stale host-down candidate without changing the result.
        await engine.update(rules: NotificationRuleSet(
            cooldown: .seconds(300),
            alertTypes: [.hostDown, .internetLoss]
        ))
        await center.releaseSchedule()
        await first.value

        let attempts = await center.scheduleAttemptCount()
        XCTAssertEqual(attempts, 2, "the stale host-down candidate must recheck the current cooldown")
        recorded = await center.recordedRequests()
        XCTAssertEqual(recorded.map(\.title), ["Test Host is down"])
    }

    func testStaleHighLatencyCandidateRechecksThresholdAfterFailedInternetLossAwait() async throws {
        let center = ControlledIOSNotificationCenter(authorization: .authorized)
        await center.armBlockingFailure()
        let host = makeHost()
        let engine = PingScopeIOSNotificationEngine(
            center: center,
            rules: NotificationRuleSet(
                cooldown: .zero,
                alertTypes: [.internetLoss, .highLatency],
                latencyThreshold: .milliseconds(250),
                highLatencyConsecutiveSamples: 1
            ),
            hosts: [host],
            includesAllHosts: true
        )
        let result = PingResult(
            id: UUID(),
            hostID: host.id,
            address: host.address,
            method: host.method,
            port: host.port,
            timestamp: Date(timeIntervalSince1970: 3_460),
            latency: .milliseconds(300),
            failureReason: .timeout
        ).withHostMetadata(from: host)
        let engineForTask = engine
        let first = Task {
            await engineForTask.ingest(
                result,
                previousStatus: .healthy,
                currentStatus: .healthy
            )
        }
        let started = await center.waitForScheduleAttemptCount(1, timeout: .seconds(1))
        guard started else {
            await center.releaseSchedule()
            first.cancel()
            return XCTFail("internet-loss schedule did not start")
        }
        await engine.update(rules: NotificationRuleSet(
            cooldown: .zero,
            alertTypes: [.internetLoss, .highLatency],
            latencyThreshold: .milliseconds(500),
            highLatencyConsecutiveSamples: 1
        ))
        await center.releaseSchedule()
        await first.value

        let attempts = await center.scheduleAttemptCount()
        XCTAssertEqual(attempts, 1, "raising the latency threshold during the await must suppress the stale candidate")
    }

    func testDisablingHostDuringInternetLossAttemptSuppressesHostDownFallback() async throws {
        let center = ControlledIOSNotificationCenter(
            authorization: .authorized,
            failSchedules: true,
            blockNextSchedule: true
        )
        let host = makeHost()
        let engine = PingScopeIOSNotificationEngine(
            center: center,
            rules: NotificationRuleSet(
                cooldown: .zero,
                alertTypes: [.internetLoss, .hostDown]
            ),
            hosts: [host],
            includesAllHosts: true
        )
        let firstResult = failure(host: host, at: Date(timeIntervalSince1970: 3_470))
        let engineForTask = engine
        let first = Task {
            await engineForTask.ingest(
                firstResult,
                previousStatus: .healthy,
                currentStatus: .down
            )
        }
        let started = await center.waitForScheduleAttemptCount(1)
        guard started else {
            await center.releaseSchedule()
            first.cancel()
            return XCTFail("internet-loss schedule did not start")
        }
        var disabled = host
        disabled.isEnabled = false
        await engine.update(hosts: [disabled], includesAllHosts: true)
        await center.releaseSchedule()
        await first.value

        let attempts = await center.scheduleAttemptCount()
        XCTAssertEqual(attempts, 1, "a host disabled during the outage await must not receive a host-down fallback")
    }

    func testStaleHostDownCandidateIsSuppressedAfterNewerRecoveryResult() async throws {
        let center = ControlledIOSNotificationCenter(
            authorization: .authorized,
            failSchedules: true,
            blockNextSchedule: true
        )
        let host = makeHost()
        let engine = PingScopeIOSNotificationEngine(
            center: center,
            rules: NotificationRuleSet(
                cooldown: .zero,
                alertTypes: [.internetLoss, .hostDown]
            ),
            hosts: [host],
            includesAllHosts: true
        )
        let failedResult = failure(host: host, at: Date(timeIntervalSince1970: 3_490))
        let engineForTask = engine
        let first = Task {
            await engineForTask.ingest(
                failedResult,
                previousStatus: .healthy,
                currentStatus: .down
            )
        }
        let started = await center.waitForScheduleAttemptCount(1)
        guard started else {
            await center.releaseSchedule()
            first.cancel()
            return XCTFail("internet-loss schedule did not start")
        }
        let recovered = PingResult.success(
            hostID: host.id,
            latency: .milliseconds(20),
            timestamp: Date(timeIntervalSince1970: 3_491)
        )
        await engine.ingest(
            recovered,
            previousStatus: .down,
            currentStatus: .healthy
        )
        await center.releaseSchedule()
        await first.value

        let attempts = await center.scheduleAttemptCount()
        XCTAssertEqual(
            attempts,
            1,
            "a newer result for the host must suppress the stale host-down fallback after recovery"
        )
        let recorded = await center.recordedRequests()
        XCTAssertTrue(recorded.isEmpty)
    }

    func testAllHostsInternetLossIgnoresEnabledUnsupportedMethodHost() async throws {
        let center = RecordingIOSNotificationCenter(authorization: .authorized)
        let measurable = makeHost(id: UUID(), name: "Measurable")
        let future = HostConfig(id: UUID(), displayName: "Future", address: "future.example", method: .tcp, port: 443)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(future)) as? [String: Any])
        object["method"] = "quic"
        let foreign = try JSONDecoder().decode(
            HostConfig.self,
            from: JSONSerialization.data(withJSONObject: object)
        )
        let engine = PingScopeIOSNotificationEngine(
            center: center,
            rules: NotificationRuleSet(cooldown: .seconds(0), alertTypes: [.internetLoss]),
            hosts: [measurable, foreign],
            includesAllHosts: true
        )
        let date = Date(timeIntervalSince1970: 3_000)

        await engine.ingest(
            failure(host: measurable, at: date),
            previousStatus: .healthy,
            currentStatus: .down
        )

        let requests = await center.requests()
        XCTAssertEqual(
            requests.filter { $0.title == "Internet connection lost" }.count,
            1,
            "an unmeasurable foreign-method host must not block internet-loss evaluation"
        )
    }

    func testReaddedHostBeforeLateScheduleDoesNotRestoreOldCooldown() async throws {
        let center = ControlledIOSNotificationCenter(authorization: .authorized, blockNextSchedule: true)
        let host = makeHost()
        let engine = PingScopeIOSNotificationEngine(
            center: center,
            rules: NotificationRuleSet(cooldown: .seconds(300), alertTypes: [.hostDown]),
            hosts: [host]
        )
        await engine.refreshAuthorization()
        let start = Date(timeIntervalSince1970: 3_600)
        let firstResult = failure(host: host, at: start)
        let engineForTask = engine
        let first = Task {
            await engineForTask.ingest(
                firstResult,
                previousStatus: .healthy,
                currentStatus: .down
            )
        }
        let started = await center.waitForScheduleAttemptCount(1)
        guard started else {
            await center.releaseSchedule()
            first.cancel()
            return XCTFail("the first schedule never started")
        }
        await engine.update(hosts: [], includesAllHosts: false)
        // Re-add the same UUID before the old schedule returns: it is a new
        // membership generation, so the stale candidate must not commit.
        await engine.update(hosts: [host], includesAllHosts: false)
        await center.releaseSchedule()
        await first.value

        await engine.ingest(
            failure(host: host, at: start.addingTimeInterval(30)),
            previousStatus: .healthy,
            currentStatus: .down
        )
        let attempts = await center.scheduleAttemptCount()
        XCTAssertEqual(attempts, 2, "an old membership generation must not restore cooldown onto a re-added host")
    }

    func testLateScheduleCompletionAfterHostRemovalDoesNotRestoreCooldown() async throws {
        let center = ControlledIOSNotificationCenter(authorization: .authorized, blockNextSchedule: true)
        let host = makeHost()
        let engine = PingScopeIOSNotificationEngine(
            center: center,
            rules: NotificationRuleSet(cooldown: .seconds(300), alertTypes: [.hostDown]),
            hosts: [host]
        )
        await engine.refreshAuthorization()
        let start = Date(timeIntervalSince1970: 3_500)
        let firstResult = failure(host: host, at: start)
        let engineForTask = engine

        let first = Task {
            await engineForTask.ingest(
                firstResult,
                previousStatus: .healthy,
                currentStatus: .down
            )
        }
        let started = await center.waitForScheduleAttemptCount(1)
        guard started else {
            await center.releaseSchedule()
            first.cancel()
            return XCTFail("the first schedule never started")
        }
        // Scope update removes the host while its schedule is suspended.
        await engine.update(hosts: [], includesAllHosts: false)
        await center.releaseSchedule()
        await first.value

        // Re-add the host and fire a new transition inside the old cooldown.
        await engine.update(hosts: [host], includesAllHosts: false)
        await engine.ingest(
            failure(host: host, at: start.addingTimeInterval(30)),
            previousStatus: .healthy,
            currentStatus: .down
        )
        let attempts = await center.scheduleAttemptCount()
        XCTAssertEqual(
            attempts,
            2,
            "a late commit must not recreate a pruned host's cooldown"
        )
    }

    private func makeHost(id: UUID = UUID(), name: String = "Test Host") -> HostConfig {
        HostConfig(id: id, displayName: name, address: "1.1.1.1")
    }

    private func failure(host: HostConfig, at date: Date) -> PingResult {
        .failure(hostID: host.id, reason: .timeout, timestamp: date)
    }
}

private actor RecordingIOSNotificationCenter: PingScopeIOSNotificationScheduling {
    private var delayedLookup: (AsyncFirstResult<Bool>, AsyncFirstResult<PingScopeIOSNotificationAuthorization>)?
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

    func delayNextLookup(started: AsyncFirstResult<Bool>, result: AsyncFirstResult<PingScopeIOSNotificationAuthorization>) {
        delayedLookup = (started, result)
    }

    func authorizationStatus() async -> PingScopeIOSNotificationAuthorization {
        authorizationStatusCount += 1
        if let (started, result) = delayedLookup {
            delayedLookup = nil
            await started.finish(true)
            return (try? await result.value()) ?? .unknown
        }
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
    private var attemptedRequestTitles: [String] = []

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
        attemptedRequestTitles.append(request.title)
        let shouldFail = failSchedules
        if blockNextSchedule {
            blockNextSchedule = false
            await withCheckedContinuation { continuation in
                scheduleGate = continuation
            }
        }
        if shouldFail {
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

    func attemptedRequestTitlesSnapshot() -> [String] {
        attemptedRequestTitles
    }

    func setAuthorization(_ value: PingScopeIOSNotificationAuthorization) {
        authorization = value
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

    func armBlockingFailure() {
        failSchedules = true
        blockNextSchedule = true
    }

    func waitForScheduleAttemptCount(_ count: Int, timeout: Duration = .seconds(1)) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while scheduleAttempts < count {
            if ContinuousClock.now >= deadline || Task.isCancelled { return false }
            try? await Task.sleep(for: .milliseconds(2))
        }
        return true
    }

    func releaseSchedule() {
        blockNextSchedule = false
        let continuation = scheduleGate
        scheduleGate = nil
        continuation?.resume()
    }
}

private final class NotificationTestMonotonicClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: ContinuousClock.Instant

    init(start: ContinuousClock.Instant = ContinuousClock.now) {
        current = start
    }

    private var onRead: (@Sendable () -> Void)?

    func observeNextRead(_ callback: @escaping @Sendable () -> Void) {
        lock.withLock { onRead = callback }
    }

    var now: ContinuousClock.Instant {
        let (instant, callback) = lock.withLock {
            defer { onRead = nil }
            return (current, onRead)
        }
        callback?()
        return instant
    }

    func advance(by duration: Duration) {
        lock.withLock { current = current.advanced(by: duration) }
    }
}
