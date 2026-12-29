import XCTest
@testable import PingScopeCore

final class RuntimeBehaviorTests: XCTestCase {
    func testRetargetingClearsHostCooldownAndLatencyStreakForLocalAndCloudEdits() async {
        for remote in [false, true] {
            let host = HostConfig(
                displayName: "Probe", address: "original.example",
                thresholds: LatencyThresholds(degradedMilliseconds: 100, downAfterFailures: 1)
            )
            let runtime = PingRuntime(
                hostStore: HostStore(defaultHosts: [host]),
                scheduler: MeasurementScheduler(probeFactory: HangingProbeFactory()),
                notificationRules: NotificationRuleSet(
                    cooldown: .seconds(300), alertTypes: [.highLatency, .hostDown],
                    latencyThreshold: .milliseconds(100), highLatencyConsecutiveSamples: 2
                )
            )
            let stream = await runtime.alerts()
            await runtime.ingest(.failure(hostID: host.id, reason: .timeout))
            await runtime.ingest(.success(hostID: host.id, latency: .milliseconds(400)))
            var changed = host
            changed.address = "replacement.example"
            if remote {
                _ = await runtime.reconcileAcceptedHostState(SharedHostStoreState(hosts: [changed]))
            } else {
                await runtime.upsertHost(changed)
            }
            await runtime.ingest(.success(hostID: host.id, latency: .milliseconds(400)))
            await runtime.ingest(.failure(hostID: host.id, reason: .timeout))
            await runtime.stop()
            let alerts = await collectDecisions(from: stream)
            XCTAssertEqual(alerts, [.hostDown(hostID: host.id), .hostDown(hostID: host.id)], "remote edit: \(remote)")
        }
    }

    func testPreResetNetworkChangeDeliveryCannotCommitToTheNewSession() async {
        let factory = CountingProbeFactory(result: .success(hostID: UUID(), latency: .milliseconds(7)))
        let runtime = PingRuntime(
            scheduler: MeasurementScheduler(probeFactory: factory),
            notificationRules: NotificationRuleSet(cooldown: .seconds(300), alertTypes: [.networkChange])
        )
        let delivered = await runtime.attemptNetworkChange(previousGateway: "a", currentGateway: "b") { _ in
            await runtime.reset()
            return .delivered
        }
        let next = await runtime.attemptNetworkChange(previousGateway: "b", currentGateway: "c") { _ in .delivered }
        await runtime.stop()
        XCTAssertEqual(delivered, .delivered)
        XCTAssertEqual(next, .delivered, "the previous session must not consume the new cooldown")
    }

    func testNetworkChangeCooldownStartsOnlyAfterSuccessfulDelivery() async {
        let factory = CountingProbeFactory(result: .success(hostID: UUID(), latency: .milliseconds(7)))
        let runtime = PingRuntime(
            scheduler: MeasurementScheduler(probeFactory: factory),
            notificationRules: NotificationRuleSet(cooldown: .seconds(300), alertTypes: [.networkChange])
        )
        let failed = await runtime.attemptNetworkChange(previousGateway: "a", currentGateway: "b") { _ in .retry }
        let delivered = await runtime.attemptNetworkChange(previousGateway: "b", currentGateway: "c") { _ in .delivered }
        let suppressed = await runtime.attemptNetworkChange(previousGateway: "c", currentGateway: "d") { _ in .delivered }
        XCTAssertEqual(failed, .retry)
        XCTAssertEqual(delivered, .delivered)
        XCTAssertEqual(suppressed, .suppressed)
    }

    func testConfirmedDownProbeBackoffUsesBaseForDetectionThenDoublesToCap() {
        let base = Duration.seconds(2)

        XCTAssertEqual(ProbeIdleBackoffPolicy.interval(confirmedDownFailureCount: 0, baseInterval: base), base)
        XCTAssertEqual(ProbeIdleBackoffPolicy.interval(confirmedDownFailureCount: 1, baseInterval: base), base)
        XCTAssertEqual(ProbeIdleBackoffPolicy.interval(confirmedDownFailureCount: 2, baseInterval: base), .seconds(4))
        XCTAssertEqual(ProbeIdleBackoffPolicy.interval(confirmedDownFailureCount: 3, baseInterval: base), .seconds(8))
        XCTAssertEqual(ProbeIdleBackoffPolicy.interval(confirmedDownFailureCount: 8, baseInterval: base), .seconds(30))
        XCTAssertEqual(ProbeIdleBackoffPolicy.interval(confirmedDownFailureCount: 20, baseInterval: base), .seconds(30))
    }

    func testBackoffCadenceUsesAuthoritativeStatusTransition() {
        var tracker = ProbeIdleBackoffTracker()
        let hostID = UUID()
        let failure = PingResult.failure(hostID: hostID, reason: .timeout)

        XCTAssertEqual(
            tracker.interval(
                after: failure,
                previousStatus: .degraded,
                currentStatus: .down,
                baseInterval: .seconds(2)
            ),
            .seconds(2)
        )
        XCTAssertEqual(
            tracker.interval(
                after: failure,
                previousStatus: .down,
                currentStatus: .down,
                baseInterval: .seconds(2)
            ),
            .seconds(4)
        )
    }

    func testConfirmedDownProbeBackoffResetsOnAnySuccessfulResponse() {
        let hostID = UUID()
        var health = HostHealth(
            hostID: hostID,
            thresholds: LatencyThresholds(degradedMilliseconds: 100, downAfterFailures: 3)
        )
        var tracker = ProbeIdleBackoffTracker()

        func interval(after result: PingResult) -> Duration {
            let previousStatus = health.status
            health.ingest(result)
            return tracker.interval(
                after: result,
                previousStatus: previousStatus,
                currentStatus: health.status,
                baseInterval: .seconds(2)
            )
        }

        XCTAssertEqual(interval(after: .failure(hostID: hostID, reason: .timeout)), .seconds(2))
        XCTAssertEqual(interval(after: .failure(hostID: hostID, reason: .timeout)), .seconds(2))
        XCTAssertEqual(interval(after: .failure(hostID: hostID, reason: .timeout)), .seconds(2))
        XCTAssertEqual(interval(after: .failure(hostID: hostID, reason: .timeout)), .seconds(4))
        XCTAssertEqual(interval(after: .success(hostID: hostID, latency: .milliseconds(150))), .seconds(2))
        XCTAssertEqual(interval(after: .failure(hostID: hostID, reason: .timeout)), .seconds(2))
    }

    func testHostStoreDefaultsAndPrimarySelection() async {
        let store = HostStore(defaultHosts: [.defaultInternet])

        let hosts = await store.hosts()
        XCTAssertEqual(hosts.map(\.displayName), ["Cloudflare DNS"])
        let initialPrimaryID = await store.primaryHostID()
        XCTAssertEqual(initialPrimaryID, hosts.first?.id)

        let second = HostConfig(displayName: "Router", address: "192.168.1.1")
        await store.upsert(second)
        await store.selectPrimaryHost(second.id)

        let selectedPrimaryID = await store.primaryHostID()
        let enabledHostNames = await store.enabledHosts().map(\.displayName)
        XCTAssertEqual(selectedPrimaryID, second.id)
        XCTAssertEqual(enabledHostNames, ["Cloudflare DNS", "Router"])
    }

    func testHostStoreFallbackPrimarySkipsDefaultGateway() async {
        let gateway = HostConfig.defaultGatewayHost(address: "192.168.42.1")
        let internet = HostConfig(id: UUID(), displayName: "Cloudflare DNS", address: "1.1.1.1")

        let store = HostStore(defaultHosts: [gateway, internet])
        let initialPrimaryID = await store.primaryHostID()
        XCTAssertEqual(initialPrimaryID, internet.id)

        let other = HostConfig(id: UUID(), displayName: "Google DNS", address: "8.8.8.8")
        await store.upsert(other)
        await store.delete(internet.id)
        let afterDeleteID = await store.primaryHostID()
        XCTAssertEqual(afterDeleteID, other.id)

        await store.reconcile(hosts: [gateway, other], primaryHostID: UUID())
        let afterReconcileID = await store.primaryHostID()
        XCTAssertEqual(afterReconcileID, other.id)
    }

    func testHostStoreUsesGatewayAsPrimaryOnlyWhenNothingElseExists() async {
        let gateway = HostConfig.defaultGatewayHost(address: "192.168.42.1")
        let store = HostStore(defaultHosts: [gateway])
        let primaryID = await store.primaryHostID()
        XCTAssertEqual(primaryID, gateway.id)
    }

    func testFallbackGatewayPrimaryYieldsToFirstInternetHostAdded() async {
        let gateway = HostConfig.defaultGatewayHost(address: "192.168.42.1")
        let store = HostStore(defaultHosts: [])
        await store.upsert(gateway)
        let internet = HostConfig(id: UUID(), displayName: "Quad9", address: "9.9.9.9")
        await store.upsert(internet)
        let primaryID = await store.primaryHostID()
        XCTAssertEqual(primaryID, internet.id)
    }

    func testRelaunchedGatewayOnlyPrimaryYieldsToFirstInternetHostAdded() async {
        let gateway = HostConfig.defaultGatewayHost(address: "192.168.42.1")
        let store = HostStore(defaultHosts: [gateway], primaryHostID: gateway.id)
        let internet = HostConfig(id: UUID(), displayName: "Quad9", address: "9.9.9.9")
        await store.upsert(internet)
        let primaryID = await store.primaryHostID()
        XCTAssertEqual(primaryID, internet.id)
    }

    func testExplicitGatewayPrimarySurvivesAddingAnotherInternetHost() async {
        let gateway = HostConfig.defaultGatewayHost(address: "192.168.42.1")
        let store = HostStore(defaultHosts: [.defaultInternet, gateway], primaryHostID: gateway.id)
        await store.upsert(HostConfig(id: UUID(), displayName: "Quad9", address: "9.9.9.9"))
        let primaryID = await store.primaryHostID()
        XCTAssertEqual(primaryID, gateway.id)
    }

    func testEditingOnlyInternetHostKeepsExplicitGatewayPrimary() async {
        let gateway = HostConfig.defaultGatewayHost(address: "192.168.42.1")
        var internet = HostConfig(id: UUID(), displayName: "Quad9", address: "9.9.9.9")
        let store = HostStore(defaultHosts: [internet, gateway], primaryHostID: gateway.id)
        internet.displayColor = HostDisplayColor(red: 0, green: 0, blue: 1)
        await store.upsert(internet)
        let primaryID = await store.primaryHostID()
        XCTAssertEqual(primaryID, gateway.id)
    }

    func testEnablingDisabledInternetHostTakesOverGatewayOnlyPrimary() async {
        let gateway = HostConfig.defaultGatewayHost(address: "192.168.42.1")
        var internet = HostConfig(id: UUID(), displayName: "Quad9", address: "9.9.9.9")
        internet.isEnabled = false
        let store = HostStore(defaultHosts: [gateway, internet], primaryHostID: gateway.id)
        internet.isEnabled = true
        await store.upsert(internet)
        let primaryID = await store.primaryHostID()
        XCTAssertEqual(primaryID, internet.id)
    }

    func testPrivateAddressWithExplicitRemoteTierIsNotPreferredAsPrimary() {
        let nas = HostConfig(id: UUID(), displayName: "NAS", address: "192.168.42.2", tier: .remoteService)
        let internet = HostConfig(id: UUID(), displayName: "Quad9", address: "9.9.9.9")
        XCTAssertEqual(HostConfig.preferredPrimary(in: [nas, internet])?.id, internet.id)
    }

    func testHostnameStartingWithFdIsNotLocalIPv6() {
        let hostname = HostConfig(id: UUID(), displayName: "API", address: "fd.api.example.com")
        let ula = HostConfig(id: UUID(), displayName: "ULA", address: "fd12:3456::1")
        XCTAssertFalse(hostname.requiresLocalNetworkPermission)
        XCTAssertFalse(hostname.measuresOnlyLocalNetwork)
        XCTAssertTrue(ula.requiresLocalNetworkPermission)
    }

    func testStarlinkTakesOverGatewayOnlyPrimary() async {
        let gateway = HostConfig.defaultGatewayHost(address: "192.168.1.1")
        let store = HostStore(defaultHosts: [gateway], primaryHostID: gateway.id)
        await store.upsert(.defaultStarlinkDish)
        let primaryID = await store.primaryHostID()
        XCTAssertEqual(primaryID, HostConfig.defaultStarlinkDish.id)
    }

    func testPublicHostNamedGatewayCountsAsInternetPath() {
        let apiGateway = HostConfig(id: UUID(), displayName: "AWS API Gateway", address: "api.example.com")
        XCTAssertFalse(apiGateway.measuresOnlyLocalNetwork)
    }

    func testWidgetFallbackPrimarySkipsRouter() {
        let gateway = HostConfig.defaultGatewayHost(address: "192.168.42.1")
        let internet = HostConfig(id: UUID(), displayName: "Quad9", address: "9.9.9.9")
        let snapshot = RuntimeSnapshot(hosts: [gateway, internet], primaryHostID: nil, healthByHost: [:], samplesByHost: [:])
        XCTAssertEqual(WidgetSnapshot.make(from: snapshot).primaryHostID, internet.id)
    }

    func testUntieredPrivateRouterIsNotPreferredAsPrimary() {
        let router = HostConfig(id: UUID(), displayName: "Router", address: "192.168.1.1")
        let internet = HostConfig(id: UUID(), displayName: "Quad9", address: "9.9.9.9")
        XCTAssertNil(router.tier)
        XCTAssertEqual(HostConfig.preferredPrimary(in: [router, internet])?.id, internet.id)
    }

    func testPreferredPrimarySkipsEnabledUnsupportedForeignMethodHost() throws {
        let supported = HostConfig(id: UUID(), displayName: "Quad9", address: "9.9.9.9")
        let future = HostConfig(id: UUID(), displayName: "Future", address: "future.example", method: .tcp, port: 443)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(future)) as? [String: Any])
        object["method"] = "quic"
        let foreign = try JSONDecoder().decode(
            HostConfig.self,
            from: JSONSerialization.data(withJSONObject: object)
        )

        XCTAssertEqual(
            HostConfig.preferredPrimary(in: [foreign, supported])?.id,
            supported.id,
            "automatic primary must prefer a measurable enabled host"
        )
        XCTAssertEqual(HostConfig.preferredPrimary(in: [foreign])?.id, foreign.id)
    }

    func testAutomaticUnsupportedPrimaryYieldsWhenSupportedHostIsAdded() async throws {
        let future = HostConfig(id: UUID(), displayName: "Future", address: "future.example", method: .tcp, port: 443)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(future)) as? [String: Any])
        object["method"] = "quic"
        let foreign = try JSONDecoder().decode(
            HostConfig.self,
            from: JSONSerialization.data(withJSONObject: object)
        )
        let supported = HostConfig(id: UUID(), displayName: "Quad9", address: "9.9.9.9")
        let store = HostStore(defaultHosts: [foreign])
        let initialPrimary = await store.primaryHostID()
        XCTAssertEqual(initialPrimary, foreign.id)

        await store.upsert(supported)
        let updatedPrimary = await store.primaryHostID()
        XCTAssertEqual(
            updatedPrimary,
            supported.id,
            "an automatic primary on an unsupported host must move to a measurable host when one is added"
        )
    }

    func testExplicitUnsupportedPrimarySurvivesAddingSupportedHost() async throws {
        let future = HostConfig(id: UUID(), displayName: "Future", address: "future.example", method: .tcp, port: 443)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(future)) as? [String: Any])
        object["method"] = "quic"
        let foreign = try JSONDecoder().decode(
            HostConfig.self,
            from: JSONSerialization.data(withJSONObject: object)
        )
        let supported = HostConfig(id: UUID(), displayName: "Quad9", address: "9.9.9.9")
        let store = HostStore(defaultHosts: [foreign])
        await store.selectPrimaryHost(foreign.id)

        await store.upsert(supported)
        let updatedPrimary = await store.primaryHostID()
        XCTAssertEqual(updatedPrimary, foreign.id)
    }

    func testReconcileKeepsExplicitPreferredPrimaryThroughLaterHostEnable() async throws {
        let future = HostConfig(id: UUID(), displayName: "Future", address: "future.example", method: .tcp, port: 443)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(future)) as? [String: Any])
        object["method"] = "quic"
        let foreign = try JSONDecoder().decode(
            HostConfig.self,
            from: JSONSerialization.data(withJSONObject: object)
        )
        let store = HostStore(defaultHosts: [foreign])
        await store.selectPrimaryHost(foreign.id)
        await store.reconcile(hosts: [foreign], primaryHostID: foreign.id)

        let supported = HostConfig(id: UUID(), displayName: "Quad9", address: "9.9.9.9")
        await store.upsert(supported)
        let primaryID = await store.primaryHostID()
        XCTAssertEqual(
            primaryID,
            foreign.id,
            "reconciliation must preserve explicit intent for an unsupported host that is also the automatic preference"
        )
    }

    func testUnsupportedInternetHostDoesNotBlockGatewayTakeover() async throws {
        let gateway = HostConfig.defaultGatewayHost(address: "192.168.42.1")
        let future = HostConfig(id: UUID(), displayName: "Future", address: "future.example", method: .tcp, port: 443)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(future)) as? [String: Any])
        object["method"] = "quic"
        let foreign = try JSONDecoder().decode(
            HostConfig.self,
            from: JSONSerialization.data(withJSONObject: object)
        )
        let store = HostStore(defaultHosts: [gateway, foreign])
        let supported = HostConfig(id: UUID(), displayName: "Quad9", address: "9.9.9.9")
        await store.upsert(supported)
        let primaryID = await store.primaryHostID()
        XCTAssertEqual(
            primaryID,
            supported.id,
            "an unsupported public host must not count as an internet host that keeps an automatic gateway primary"
        )
    }

    func testSupportedPrimaryEditedToUnsupportedYieldsToSupportedHost() async throws {
        let hostA = HostConfig(id: UUID(), displayName: "A", address: "a.example")
        let hostB = HostConfig(id: UUID(), displayName: "B", address: "b.example")
        let store = HostStore(defaultHosts: [hostA, hostB])
        let initialPrimary = await store.primaryHostID()
        XCTAssertEqual(initialPrimary, hostA.id)

        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(hostA)) as? [String: Any])
        object["method"] = "quic"
        let foreign = try JSONDecoder().decode(
            HostConfig.self,
            from: JSONSerialization.data(withJSONObject: object)
        )
        await store.upsert(foreign)
        let updatedPrimary = await store.primaryHostID()
        XCTAssertEqual(
            updatedPrimary,
            hostB.id,
            "an automatic primary edited to an unsupported method must yield to an available measurable host"
        )
    }

    func testEnabledRouterBeatsDisabledInternetHostAsPrimary() {
        let gateway = HostConfig.defaultGatewayHost(address: "192.168.42.1")
        var internet = HostConfig(id: UUID(), displayName: "Quad9", address: "9.9.9.9")
        internet.isEnabled = false
        XCTAssertEqual(HostConfig.preferredPrimary(in: [gateway, internet])?.id, gateway.id)
    }

    func testStarlinkCountsAsInternetPathForPrimary() {
        XCTAssertFalse(HostConfig.defaultStarlinkDish.measuresOnlyLocalNetwork)
        XCTAssertTrue(HostConfig.defaultGatewayHost(address: "192.168.42.1").measuresOnlyLocalNetwork)
    }

    func testHostStoreKeepsExplicitGatewayPrimary() async {
        let gateway = HostConfig.defaultGatewayHost(address: "192.168.42.1")
        let store = HostStore(defaultHosts: [.defaultInternet, gateway])
        await store.selectPrimaryHost(gateway.id)
        let primaryID = await store.primaryHostID()
        XCTAssertEqual(primaryID, gateway.id)
    }

    func testHostStoreCoalescesDefaultGatewayUpsertsByName() async {
        let existingGateway = HostConfig(
            id: UUID(),
            displayName: "Default Gateway",
            address: "192.168.42.1",
            tier: .localGateway,
            method: .tcp,
            port: 80
        )
        let store = HostStore(defaultHosts: [.defaultInternet, existingGateway], primaryHostID: existingGateway.id)
        let rediscoveredGateway = HostConfig(
            id: UUID(),
            displayName: "Default Gateway",
            address: "192.168.42.1",
            tier: .localGateway,
            method: .udp,
            port: 53
        )

        await store.upsert(rediscoveredGateway)

        let hosts = await store.hosts()
        let primaryHostID = await store.primaryHostID()
        XCTAssertEqual(hosts.map(\.displayName), ["Cloudflare DNS", "Default Gateway"])
        XCTAssertEqual(hosts.last?.id, rediscoveredGateway.id)
        XCTAssertEqual(hosts.last?.method, .udp)
        XCTAssertEqual(primaryHostID, rediscoveredGateway.id)
    }

    func testHostStoreNormalizesPersistedDefaultGatewayDuplicates() async {
        let firstGateway = HostConfig(
            id: UUID(),
            displayName: "Default Gateway",
            address: "192.168.42.1",
            tier: .localGateway,
            method: .tcp,
            port: 80
        )
        let duplicateGateway = HostConfig(
            id: UUID(),
            displayName: "Default Gateway",
            address: "192.168.42.1",
            tier: .localGateway,
            method: .tcp,
            port: 80
        )
        let store = HostStore(defaultHosts: [.defaultInternet, firstGateway, duplicateGateway], primaryHostID: duplicateGateway.id)

        let hosts = await store.hosts()
        let primaryHostID = await store.primaryHostID()

        XCTAssertEqual(hosts.map(\.displayName), ["Cloudflare DNS", "Default Gateway"])
        XCTAssertEqual(hosts.last?.id, firstGateway.id)
        XCTAssertEqual(primaryHostID, firstGateway.id)
    }

    func testMeasurementSchedulerUsesFreshProbePerMeasurement() async throws {
        let host = HostConfig(displayName: "Example", address: "example.com", interval: .milliseconds(20))
        let factory = CountingProbeFactory(result: .success(hostID: host.id, latency: .milliseconds(7)))
        let scheduler = MeasurementScheduler(probeFactory: factory)
        let stream = await scheduler.start(hosts: [host])

        var iterator = stream.makeAsyncIterator()
        _ = await iterator.next()
        _ = await iterator.next()
        await scheduler.stop()

        let createdProbeCount = await factory.createdProbeCount
        XCTAssertGreaterThanOrEqual(createdProbeCount, 2)
    }

    func testMeasurementSchedulerSkipsDisabledHosts() async {
        let disabled = HostConfig(displayName: "Disabled", address: "example.com", isEnabled: false)
        let factory = CountingProbeFactory(result: .success(hostID: disabled.id, latency: .milliseconds(7)))
        let scheduler = MeasurementScheduler(probeFactory: factory)
        _ = await scheduler.start(hosts: [disabled])

        try? await Task.sleep(for: .milliseconds(50))
        await scheduler.stop()

        let createdProbeCount = await factory.createdProbeCount
        XCTAssertEqual(createdProbeCount, 0)
    }

    func testMeasurementSchedulerSkipsLocalHostsUnlessAllowed() async {
        let router = HostConfig(displayName: "Router", address: "192.168.1.1", interval: .milliseconds(20))
        let factory = CountingProbeFactory(result: .success(hostID: router.id, latency: .milliseconds(7)))
        let scheduler = MeasurementScheduler(probeFactory: factory)
        _ = await scheduler.start(hosts: [router], allowsLocalNetworkProbes: false)

        try? await Task.sleep(for: .milliseconds(50))
        await scheduler.stop()

        let createdProbeCount = await factory.createdProbeCount
        XCTAssertEqual(createdProbeCount, 0)
    }

    func testMeasurementSchedulerRestartDoesNotLeakLateResultsFromPreviousRun() async throws {
        let oldHost = HostConfig(displayName: "Old", address: "old.example", interval: .milliseconds(20))
        let newHost = HostConfig(displayName: "New", address: "new.example", interval: .milliseconds(20))
        let scheduler = MeasurementScheduler(probeFactory: DelayedProbeFactory(delay: .milliseconds(80)))
        _ = await scheduler.start(hosts: [oldHost])

        try? await Task.sleep(for: .milliseconds(10))
        let newStream = await scheduler.start(hosts: [newHost])
        let firstResult = try await firstResult(from: newStream, timeout: .milliseconds(300))

        XCTAssertEqual(firstResult?.hostID, newHost.id)
        await scheduler.stop()
    }

    func testMeasurementSchedulerOldStreamTerminationDoesNotCancelNewRun() async throws {
        let oldHost = HostConfig(displayName: "Old", address: "old.example", interval: .milliseconds(20))
        let newHost = HostConfig(displayName: "New", address: "new.example", interval: .milliseconds(20))
        let scheduler = MeasurementScheduler(probeFactory: DelayedProbeFactory(delay: .milliseconds(20)))
        let oldStream = await scheduler.start(hosts: [oldHost])
        let oldConsumer = Task {
            var iterator = oldStream.makeAsyncIterator()
            _ = await iterator.next()
        }

        let newStream = await scheduler.start(hosts: [newHost])
        oldConsumer.cancel()
        let firstResult = try await firstResult(from: newStream, timeout: .milliseconds(300))

        XCTAssertEqual(firstResult?.hostID, newHost.id)
        await scheduler.stop()
    }

    func testMeasurementSchedulerRestartJoinsCancellationResponsivePreviousProbe() async throws {
        let oldHost = HostConfig(displayName: "Old", address: "old.example", interval: .milliseconds(20))
        let newHost = HostConfig(displayName: "New", address: "new.example", interval: .milliseconds(20))
        let scheduler = MeasurementScheduler(probeFactory: HostSensitiveProbeFactory(hangingAddress: oldHost.address))
        let oldStream = await scheduler.start(hosts: [oldHost])

        let replacementResult = try await withThrowingTaskGroup(of: PingResult?.self) { group in
            group.addTask {
                let newStream = await scheduler.start(hosts: [newHost])
                return try await firstResult(from: newStream, timeout: .milliseconds(300))
            }
            group.addTask {
                try await Task.sleep(for: .milliseconds(300))
                throw TestTimeout()
            }
            let result = try await group.next() ?? nil
            group.cancelAll()
            return result
        }

        XCTAssertEqual(replacementResult?.hostID, newHost.id)
        withExtendedLifetime(oldStream) {}
        await scheduler.stop()
    }

    func testMeasurementSchedulerRestartJoinsCooperativePreviousGeneration() async throws {
        let oldHost = HostConfig(displayName: "Old", address: "old.example", interval: .seconds(60))
        let newHost = HostConfig(displayName: "New", address: "new.example", interval: .seconds(60))
        let tracker = RestartCleanupTracker(oldHostID: oldHost.id)
        let scheduler = MeasurementScheduler(
            probeFactory: RestartCleanupProbeFactory(tracker: tracker, cleanupDelay: .milliseconds(40))
        )
        _ = await scheduler.start(hosts: [oldHost])
        await tracker.waitUntilOldProbeStarts()

        let newStream = await scheduler.start(hosts: [newHost])
        let firstResult = try await firstResult(from: newStream, timeout: .milliseconds(500))

        XCTAssertEqual(firstResult?.hostID, newHost.id)
        let newStartedAfterCleanup = await tracker.newStartedAfterOldCleanup
        XCTAssertTrue(newStartedAfterCleanup, "a replacement generation must not launch before cooperative cleanup joins")
        await scheduler.stop()
    }

    func testMeasurementSchedulerRestartWaitsForExplicitPriorGenerationCleanupGate() async throws {
        let oldHost = HostConfig(displayName: "Old", address: "old.example", interval: .seconds(60))
        let newHost = HostConfig(displayName: "New", address: "new.example", interval: .seconds(60))
        let tracker = StrictSchedulerJoinTracker(oldHostID: oldHost.id)
        let callState = SchedulerCallState()
        let scheduler = MeasurementScheduler(probeFactory: StrictSchedulerJoinProbeFactory(tracker: tracker))
        _ = await scheduler.start(hosts: [oldHost])
        guard await tracker.waitUntilOldProbeStarts(timeout: .seconds(1)) else {
            await tracker.releaseOldCleanup()
            await scheduler.stop()
            return XCTFail("old probe did not start before deadline")
        }

        let restartTask = Task {
            let stream = await scheduler.start(hosts: [newHost])
            await callState.recordReturn()
            return stream
        }
        guard await tracker.waitUntilOldCancellationStarts(timeout: .seconds(1)) else {
            await tracker.releaseOldCleanup()
            _ = await restartTask.value
            await scheduler.stop()
            return XCTFail("restart did not cancel the old probe before deadline")
        }
        try await Task.sleep(for: .milliseconds(150))

        let restartReturnedWhileCleanupWasGated = await callState.didReturn
        let replacementStartedWhileCleanupWasGated = await tracker.didNewProbeStart
        XCTAssertFalse(restartReturnedWhileCleanupWasGated)
        XCTAssertFalse(replacementStartedWhileCleanupWasGated)

        await tracker.releaseOldCleanup()
        let newStream = await restartTask.value
        let firstResult = try await firstResult(from: newStream, timeout: .milliseconds(300))
        XCTAssertEqual(firstResult?.hostID, newHost.id)
        let cleanupFinishedBeforeReplacement = await tracker.newStartedAfterOldCleanup
        XCTAssertTrue(cleanupFinishedBeforeReplacement)
        await scheduler.stop()
    }

    func testMeasurementSchedulerStopWaitsForExplicitPriorGenerationCleanupGate() async throws {
        let oldHost = HostConfig(displayName: "Old", address: "old.example", interval: .seconds(60))
        let tracker = StrictSchedulerJoinTracker(oldHostID: oldHost.id)
        let callState = SchedulerCallState()
        let scheduler = MeasurementScheduler(probeFactory: StrictSchedulerJoinProbeFactory(tracker: tracker))
        _ = await scheduler.start(hosts: [oldHost])
        guard await tracker.waitUntilOldProbeStarts(timeout: .seconds(1)) else {
            await tracker.releaseOldCleanup()
            await scheduler.stop()
            return XCTFail("old probe did not start before deadline")
        }

        let stopTask = Task {
            await scheduler.stop()
            await callState.recordReturn()
        }
        guard await tracker.waitUntilOldCancellationStarts(timeout: .seconds(1)) else {
            await tracker.releaseOldCleanup()
            await stopTask.value
            return XCTFail("stop did not cancel the old probe before deadline")
        }
        try await Task.sleep(for: .milliseconds(150))

        let stopReturnedWhileCleanupWasGated = await callState.didReturn
        XCTAssertFalse(stopReturnedWhileCleanupWasGated)

        await tracker.releaseOldCleanup()
        await stopTask.value
        let stopReturnedAfterCleanup = await callState.didReturn
        XCTAssertTrue(stopReturnedAfterCleanup)
    }

    func testSchedulerBuffersRealisticBurstWithoutDroppingResults() async throws {
        // The scheduler's result stream is bufferingNewest(1024): deep enough
        // that a realistic burst survives a stalled consumer intact -- the old
        // bufferingNewest(1) policy conflated results and skewed loss stats.
        // Two hosts each produce 150 results while nothing consumes; all 300
        // must then drain out with per-host counts exact.
        let hostA = HostConfig(displayName: "A", address: "a.example", interval: .milliseconds(1))
        let hostB = HostConfig(displayName: "B", address: "b.example", interval: .milliseconds(1))
        let perHost = 150
        let scheduler = MeasurementScheduler(
            probeFactory: LimitedBurstProbeFactory(limit: perHost),
            clock: ImmediateClock()
        )
        let stream = await scheduler.start(hosts: [hostA, hostB])

        // Both host loops finish their whole burst before we read a single result.
        try await Task.sleep(for: .seconds(1.5))

        let expected = perHost * 2
        let consumer = Task { () -> [UUID: Int] in
            var received: [UUID: Int] = [:]
            var total = 0
            for await result in stream {
                received[result.hostID, default: 0] += 1
                total += 1
                if total == expected { break }
            }
            return received
        }
        let deadline = Task {
            try? await Task.sleep(for: .seconds(5))
            consumer.cancel()
        }
        let received = await consumer.value
        deadline.cancel()

        XCTAssertEqual(received[hostA.id], perHost, "dropped results for host A: \(received)")
        XCTAssertEqual(received[hostB.id], perHost, "dropped results for host B: \(received)")
        await scheduler.stop()
    }

    func testMeasurementSchedulerLimitsConcurrentProbeMeasurements() async throws {
        let hosts = (0..<5).map { index in
            HostConfig(displayName: "Host \(index)", address: "host-\(index).example", interval: .seconds(60))
        }
        let tracker = ConcurrentProbeTracker()
        let scheduler = MeasurementScheduler(
            probeFactory: ConcurrentProbeFactory(delay: .milliseconds(700), tracker: tracker),
            maxConcurrentProbes: 2
        )
        _ = await scheduler.start(hosts: hosts)

        try await Task.sleep(for: .seconds(2))
        await scheduler.stop()

        let maxConcurrentMeasurements = await tracker.maxConcurrentMeasurements
        XCTAssertGreaterThan(maxConcurrentMeasurements, 0)
        XCTAssertLessThanOrEqual(maxConcurrentMeasurements, 2)
    }

    func testMeasurementSchedulerSkipsForeignMethodHosts() async throws {
        let host = HostConfig(displayName: "Future", address: "future.example", method: .tcp, port: 443)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(host)) as? [String: Any])
        object["method"] = "quic"
        let foreign = try JSONDecoder().decode(
            HostConfig.self,
            from: JSONSerialization.data(withJSONObject: object)
        )
        let supported = HostConfig(displayName: "Supported", address: "supported.example")
        let tracker = ProbeAdmissionTracker()
        let logs = LockedLogBuffer()
        let scheduler = MeasurementScheduler(
            probeFactory: AdmissionRecordingProbeFactory(tracker: tracker),
            logger: { logs.append($0) }
        )

        _ = await scheduler.start(hosts: [foreign, supported])
        let classification = logs.snapshot()
        XCTAssertTrue(
            classification.contains {
                $0.contains("scheduler start")
                    && $0.contains("hosts=2")
                    && $0.contains("measurable=1")
                    && $0.contains("unsupported=1")
            },
            "scheduler must classify the foreign host as unmeasurable: \(classification)"
        )
        guard await tracker.waitForHost(supported.id, timeout: .seconds(1)) else {
            await scheduler.stop()
            return XCTFail("supported positive-control host was not admitted to a probe")
        }
        // Let any incorrectly admitted foreign-host task reach the probe too.
        try await Task.sleep(for: .milliseconds(50))
        let measuredHostIDs = await tracker.measuredHostIDs()
        XCTAssertEqual(
            measuredHostIDs,
            [supported.id],
            "a foreign method must not be admitted as a TCP probe; supported host is the positive control"
        )
        await scheduler.stop()
    }

    func testMeasurementSchedulerRejectsStaleRuntimeGenerationStartAfterStop() async throws {
        let host = HostConfig(displayName: "Example", address: "example.com", interval: .seconds(60))
        let gate = ProbeResultGate()
        let scheduler = MeasurementScheduler(probeFactory: GatedSuccessProbeFactory(gate: gate))

        await scheduler.stop(runtimeGeneration: 2)
        let stale = await scheduler.start(hosts: [host], runtimeGeneration: 1)
        let staleResult = try await firstResult(from: stale, timeout: .milliseconds(120))
        XCTAssertNil(staleResult, "an older restart arriving after a newer pause must not start probes")
        let countAfterStale = await gate.measurementCount()
        XCTAssertEqual(countAfterStale, 0)

        let live = await scheduler.start(hosts: [host], runtimeGeneration: 3)
        let firstLive = try await firstResult(from: live, timeout: .milliseconds(500))
        XCTAssertNotNil(firstLive)
        await scheduler.stop(runtimeGeneration: 4)

        await gate.hold()
        let current = await scheduler.start(hosts: [host], runtimeGeneration: 5)
        let probeStarted = await gate.waitUntilProbeStarted(timeout: .seconds(1))
        XCTAssertTrue(probeStarted, "generation 5 must start its probe before the stale stop")
        await scheduler.stop(runtimeGeneration: 4)
        await gate.release()
        let firstCurrent = try await firstResult(from: current, timeout: .milliseconds(500))
        XCTAssertNotNil(firstCurrent, "a stale pause must not stop a newer restart")
        await scheduler.stop(runtimeGeneration: 6)
    }

    func testRuntimePublishesOneShotAlertEventsOnDedicatedStream() async throws {
        let host = HostConfig(
            displayName: "Example",
            address: "example.com",
            thresholds: LatencyThresholds(degradedMilliseconds: 100, downAfterFailures: 1)
        )
        let store = HostStore(defaultHosts: [host])
        let runtime = PingRuntime(hostStore: store, scheduler: MeasurementScheduler(probeFactory: CountingProbeFactory(result: .failure(hostID: host.id, reason: .timeout))))
        let alertStream = await runtime.alerts()

        await runtime.ingest(.failure(hostID: host.id, reason: .timeout))
        await runtime.stop()

        let decisions = await collectDecisions(from: alertStream)
        XCTAssertEqual(decisions, [.remoteServiceDown(hostIDs: [host.id])])
    }

    func testRuntimeAlertBufferCoalescesUnobservedTransitionPairsToBoundBurst() async {
        let host = HostConfig(
            displayName: "Flapping",
            address: "flapping.example",
            thresholds: LatencyThresholds(degradedMilliseconds: 100, downAfterFailures: 1)
        )
        let runtime = PingRuntime(
            hostStore: HostStore(defaultHosts: [host]),
            scheduler: MeasurementScheduler(probeFactory: HangingProbeFactory()),
            notificationRules: NotificationRuleSet(
                cooldown: .seconds(0),
                alertTypes: [.hostDown, .recovered]
            )
        )
        // Attach a subscriber but deliberately do not request its first element;
        // the delivery queue, rather than only the pre-subscription queue, must
        // remain finite while the host flaps.
        let alertStream = await runtime.alerts()
        let base = Date(timeIntervalSince1970: 15_000)
        for index in 0..<400 {
            await runtime.ingest(.failure(
                hostID: host.id,
                reason: .timeout,
                timestamp: base.addingTimeInterval(Double(index * 2))
            ))
            await runtime.ingest(.success(
                hostID: host.id,
                latency: .milliseconds(8),
                timestamp: base.addingTimeInterval(Double(index * 2 + 1))
            ))
        }
        await runtime.ingest(.failure(
            hostID: host.id,
            reason: .timeout,
            timestamp: base.addingTimeInterval(1_000)
        ))
        await runtime.stop()

        let decisions = await collectDecisions(from: alertStream)
        XCTAssertEqual(decisions, [.hostDown(hostID: host.id)])
    }

    func testAlertBufferRetainsRecoveryForTransitionDiscardedAtCapacity() {
        let hostIDs = (0..<129).map { _ in UUID() }
        var buffer = RuntimeAlertEventBuffer(capacity: 128)
        for hostID in hostIDs {
            buffer.append(RuntimeAlertEvent(decisions: [.hostDown(hostID: hostID)], hosts: []))
        }

        buffer.append(RuntimeAlertEvent(decisions: [.recovered(hostID: hostIDs[0])], hosts: []))

        var decisions: [AlertDecision] = []
        while let event = buffer.popFirst() {
            decisions.append(contentsOf: event.decisions)
        }
        XCTAssertTrue(
            decisions.contains(.recovered(hostID: hostIDs[0])),
            "discarding an undelivered down edge must advance its tracked state so recovery is not lost"
        )
    }

    func testAlertBufferPreservesEventSequenceThroughBatchingAndCoalescing() throws {
        let hostA = UUID()
        let hostB = UUID()
        var ordinary = RuntimeAlertEventBuffer(capacity: 8)
        let batch = RuntimeAlertEvent(
            decisions: [.hostDown(hostID: hostA), .highLatency(hostID: hostB)],
            hosts: [],
            sequence: 17
        )
        ordinary.append(batch)
        XCTAssertEqual(ordinary.popFirst(), batch)

        var pressured = RuntimeAlertEventBuffer(capacity: 2)
        pressured.append(RuntimeAlertEvent(decisions: [.hostDown(hostID: hostA)], hosts: [], sequence: 18))
        pressured.append(RuntimeAlertEvent(decisions: [.recovered(hostID: hostA)], hosts: [], sequence: 19))
        pressured.append(RuntimeAlertEvent(decisions: [.hostDown(hostID: hostB)], hosts: [], sequence: 20))
        let retained = try XCTUnwrap(pressured.popFirst())
        XCTAssertEqual(retained.decisions, [.hostDown(hostID: hostB)])
        XCTAssertEqual(retained.sequence, 20, "Coalescing must retain the newest decision's publication sequence.")
        XCTAssertNil(pressured.popFirst())
        XCTAssertEqual(RuntimeAlertEvent(decisions: [], hosts: []).sequence, 0)
    }

    func testRuntimeSuppressesAlertEventsForMutedHosts() async throws {
        let host = HostConfig(
            displayName: "Muted",
            address: "example.com",
            thresholds: LatencyThresholds(degradedMilliseconds: 100, downAfterFailures: 1),
            notifications: .muted
        )
        let store = HostStore(defaultHosts: [host])
        let runtime = PingRuntime(hostStore: store, scheduler: MeasurementScheduler(probeFactory: CountingProbeFactory(result: .failure(hostID: host.id, reason: .timeout))))
        let alertStream = await runtime.alerts()

        await runtime.ingest(.failure(hostID: host.id, reason: .timeout))
        await runtime.stop()

        let decisions = await collectDecisions(from: alertStream)
        XCTAssertEqual(decisions, [])
    }

    func testRuntimeSuppressesPartialHostRecoveryDuringBroadOutage() async throws {
        let thresholds = LatencyThresholds(degradedMilliseconds: 100, downAfterFailures: 1)
        let hostA = HostConfig(displayName: "A", address: "a.example", thresholds: thresholds)
        let hostB = HostConfig(displayName: "B", address: "b.example", thresholds: thresholds)
        let runtime = PingRuntime(
            hostStore: HostStore(defaultHosts: [hostA, hostB]),
            scheduler: MeasurementScheduler(probeFactory: HangingProbeFactory()),
            notificationRules: NotificationRuleSet(cooldown: .seconds(0), diagnosisSensitivity: .sensitive)
        )
        let alertStream = await runtime.alerts()
        let base = Date(timeIntervalSince1970: 7_000)

        await runtime.ingest(.failure(hostID: hostA.id, reason: .timeout, timestamp: base))
        await runtime.ingest(.failure(hostID: hostB.id, reason: .timeout, timestamp: base.addingTimeInterval(1)))
        // Host A recovers while Host B is still down. This used to create a
        // host-level recovery notification in the middle of an internet outage.
        await runtime.ingest(.success(hostID: hostA.id, latency: .milliseconds(8), timestamp: base.addingTimeInterval(2)))
        await runtime.stop()

        let decisions = await collectDecisions(from: alertStream)
        XCTAssertFalse(decisions.contains(.recovered(hostID: hostA.id)), "expected partial recovery to be coalesced in \(decisions)")
        XCTAssertFalse(decisions.contains(.pathRecovered), "expected no path recovery until every outage host recovers in \(decisions)")
    }

    func testRuntimeObservedTransitionsUpdateSuppressionBookkeepingWhenNoAlertCandidateExists() async throws {
        let thresholds = LatencyThresholds(degradedMilliseconds: 100, downAfterFailures: 1)
        let hostA = HostConfig(displayName: "A", address: "a.example", thresholds: thresholds)
        let hostB = HostConfig(displayName: "B", address: "b.example", thresholds: thresholds)
        let runtime = PingRuntime(
            hostStore: HostStore(defaultHosts: [hostA, hostB]),
            scheduler: MeasurementScheduler(probeFactory: HangingProbeFactory()),
            notificationRules: NotificationRuleSet(cooldown: .seconds(0), alertTypes: [.internetLoss])
        )
        let alertStream = await runtime.alerts()
        let base = Date(timeIntervalSince1970: 7_500)

        // Outage delivers internetLoss and records both failing hosts in the
        // recovery-suppression set. hostDown/recovered candidates are disabled
        // here, so the observed transitions below hit the no-candidate path.
        await runtime.ingest(.failure(hostID: hostA.id, reason: .timeout, timestamp: base))
        await runtime.ingest(.failure(hostID: hostB.id, reason: .timeout, timestamp: base.addingTimeInterval(1)))
        await runtime.ingest(.success(hostID: hostB.id, latency: .milliseconds(8), timestamp: base.addingTimeInterval(2)))
        await runtime.ingest(.success(hostID: hostA.id, latency: .milliseconds(8), timestamp: base.addingTimeInterval(3)))

        // Enable per-host alerts for a later genuine down/recovery pair. If
        // host B's observed recovery during the outage had not removed it
        // from the suppression set, the stale ID would swallow the recovery.
        await runtime.updateNotificationRules(NotificationRuleSet(
            cooldown: .seconds(0),
            alertTypes: [.hostDown, .recovered],
            notifyOnRecovery: true
        ))
        await runtime.ingest(.failure(hostID: hostB.id, reason: .timeout, timestamp: base.addingTimeInterval(10)))
        await runtime.ingest(.success(hostID: hostB.id, latency: .milliseconds(6), timestamp: base.addingTimeInterval(11)))
        await runtime.stop()

        let decisions = await collectDecisions(from: alertStream)
        XCTAssertTrue(decisions.contains(.hostDown(hostID: hostB.id)), "genuine later down alert missing: \(decisions)")
        XCTAssertTrue(
            decisions.contains(.recovered(hostID: hostB.id)),
            "observed recovery while no candidate existed must clear stale suppression: \(decisions)"
        )
    }

    func testRuntimeScheduledIngestAcceptsNewerCompletionAfterBackwardClockCorrection() async throws {
        let host = HostConfig(
            displayName: "Example",
            address: "example.com",
            thresholds: LatencyThresholds(degradedMilliseconds: 100, downAfterFailures: 1)
        )
        let runtime = PingRuntime(
            hostStore: HostStore(defaultHosts: [host]),
            scheduler: MeasurementScheduler(probeFactory: HangingProbeFactory())
        )
        let alertStream = await runtime.alerts()
        let anchor = Date()

        // Scheduler-delivered results arrive in completion order; the second
        // completion has an earlier timestamp after the wall clock stepped
        // back, but is still the current result and must count immediately.
        await runtime.ingestScheduled(.success(
            hostID: host.id,
            latency: .milliseconds(5),
            timestamp: anchor
        ).withHostMetadata(from: host))
        await runtime.ingestScheduled(.failure(
            hostID: host.id,
            reason: .timeout,
            timestamp: anchor.addingTimeInterval(-0.2)
        ).withHostMetadata(from: host))
        let snapshot = await runtime.currentSnapshot()
        XCTAssertEqual(snapshot.healthByHost[host.id]?.status, .down)
        await runtime.stop()

        let decisions = await collectDecisions(from: alertStream)
        XCTAssertFalse(
            decisions.isEmpty,
            "a newer scheduler completion after a backward clock step must still alert: \(decisions)"
        )
    }

    func testRuntimeDropsScheduledResultFromRetiredEndpointBeforeStateChanges() async throws {
        let host = HostConfig(
            displayName: "Example",
            address: "old.example",
            thresholds: LatencyThresholds(degradedMilliseconds: 100, downAfterFailures: 1)
        )
        let historyStore = DelayedHistoryStore(appendDelay: .milliseconds(1))
        let runtime = PingRuntime(
            hostStore: HostStore(defaultHosts: [host]),
            scheduler: MeasurementScheduler(probeFactory: HangingProbeFactory()),
            historyStore: historyStore
        )
        let alertStream = await runtime.alerts()
        let oldEndpointFailure = PingResult.failure(hostID: host.id, reason: .timeout)
            .withHostMetadata(from: host)

        var updated = host
        updated.address = "new.example"
        await runtime.upsertHost(updated)
        // Buffered scheduler delivery captured with the old endpoint must be
        // dropped before health, samples, history, or alerts change.
        await runtime.ingestScheduled(oldEndpointFailure)

        let snapshot = await runtime.currentSnapshot()
        XCTAssertNil(snapshot.healthByHost[host.id]?.latestResult)
        XCTAssertTrue(snapshot.samplesByHost[host.id]?.samples.isEmpty ?? true)

        let newEndpointResult = PingResult.success(
            hostID: host.id,
            latency: .milliseconds(6)
        ).withHostMetadata(from: updated)
        await runtime.ingestScheduled(newEndpointResult)
        await runtime.stop()

        let decisions = await collectDecisions(from: alertStream)
        XCTAssertTrue(decisions.isEmpty, "old endpoint result must not alert: \(decisions)")
        let persisted = await historyStore.samples(hostID: host.id, since: .distantPast, limit: 10)
        XCTAssertFalse(
            persisted.contains { $0.id == oldEndpointFailure.id },
            "retired endpoint result must not enter persisted history"
        )
        XCTAssertTrue(
            persisted.contains { $0.id == newEndpointResult.id },
            "current endpoint result must still be persisted"
        )
    }

    func testRuntimeDropsScheduledResultFromRetiredGenerationAfterEndpointRoundTrip() async throws {
        let original = HostConfig(
            displayName: "Example",
            address: "old.example",
            thresholds: LatencyThresholds(degradedMilliseconds: 100, downAfterFailures: 1)
        )
        var edited = original
        edited.address = "new.example"
        let historyStore = DelayedHistoryStore(appendDelay: .milliseconds(1))
        let runtime = PingRuntime(
            hostStore: HostStore(defaultHosts: [original]),
            scheduler: MeasurementScheduler(probeFactory: HangingProbeFactory()),
            historyStore: historyStore
        )
        // Start the original A run first, then A -> B -> A edit round trips
        // retire that run's generation while the current endpoint matches A.
        await runtime.start() // generation 1 (original endpoint)
        await runtime.upsertHost(edited) // generation 2
        await runtime.upsertHost(original) // generation 3
        let staleResult = PingResult.success(
            hostID: original.id,
            latency: .milliseconds(7)
        ).withHostMetadata(from: original)

        await runtime.ingestScheduled(staleResult, lifecycleGeneration: 1)
        let afterStale = await runtime.currentSnapshot()
        XCTAssertNil(
            afterStale.healthByHost[original.id]?.latestResult,
            "a result from a retired consumer generation must be dropped even if the endpoint matches again"
        )
        XCTAssertTrue(afterStale.samplesByHost[original.id]?.samples.isEmpty ?? true)

        let currentResult = PingResult.success(
            hostID: original.id,
            latency: .milliseconds(8)
        ).withHostMetadata(from: original)
        await runtime.ingestScheduled(currentResult, lifecycleGeneration: 3)
        let afterCurrent = await runtime.currentSnapshot()
        XCTAssertEqual(afterCurrent.healthByHost[original.id]?.latestResult?.id, currentResult.id)
        await runtime.stop()

        let persisted = await historyStore.samples(hostID: original.id, since: .distantPast, limit: 10)
        XCTAssertEqual(persisted.map(\.id), [currentResult.id])
    }

    func testRuntimeHighLatencyRecoveryClearsStaleRecoverySuppression() async throws {
        let host = HostConfig(
            displayName: "Example",
            address: "example.com",
            thresholds: LatencyThresholds(degradedMilliseconds: 100, downAfterFailures: 1)
        )
        let runtime = PingRuntime(
            hostStore: HostStore(defaultHosts: [host]),
            scheduler: MeasurementScheduler(probeFactory: HangingProbeFactory()),
            notificationRules: NotificationRuleSet(
                cooldown: .seconds(0),
                alertTypes: [.highLatency, .remoteServiceDown],
                latencyThreshold: .milliseconds(50),
                highLatencyConsecutiveSamples: 1,
                notifyOnRecovery: false
            )
        )
        let alertStream = await runtime.alerts()
        let base = Date(timeIntervalSince1970: 8_000)

        // Down while diagnosis is active records the host as recovery
        // suppressed. Recovery alerts are off; a slow first success delivers
        // `.highLatency` instead of `.recovered` and must still clear that ID.
        await runtime.ingest(.failure(hostID: host.id, reason: .timeout, timestamp: base))
        await runtime.ingest(.success(hostID: host.id, latency: .milliseconds(100), timestamp: base.addingTimeInterval(1)))

        await runtime.updateNotificationRules(NotificationRuleSet(
            cooldown: .seconds(0),
            alertTypes: [.hostDown, .recovered],
            latencyThreshold: .milliseconds(250),
            notifyOnRecovery: true
        ))
        await runtime.ingest(.failure(hostID: host.id, reason: .timeout, timestamp: base.addingTimeInterval(2)))
        await runtime.ingest(.success(hostID: host.id, latency: .milliseconds(5), timestamp: base.addingTimeInterval(3)))
        await runtime.stop()

        let decisions = await collectDecisions(from: alertStream)
        XCTAssertTrue(
            decisions.contains(.recovered(hostID: host.id)),
            "high-latency recovery must clear the stale recovery-suppression ID: \(decisions)"
        )
    }

    func testRuntimeElidedHostDownDoesNotConsumeItsCooldown() async throws {
        let host = HostConfig(
            displayName: "Example",
            address: "example.com",
            thresholds: LatencyThresholds(degradedMilliseconds: 100, downAfterFailures: 1)
        )
        let runtime = PingRuntime(
            hostStore: HostStore(defaultHosts: [host]),
            scheduler: MeasurementScheduler(probeFactory: HangingProbeFactory())
        )
        let alertStream = await runtime.alerts()
        let base = Date(timeIntervalSince1970: 9_000)

        // First outage: the same-tick diagnosis supersedes the hostDown
        // transition, which is elided -- but must not burn its cooldown.
        await runtime.ingest(.failure(hostID: host.id, reason: .timeout, timestamp: base))
        await runtime.ingest(.success(hostID: host.id, latency: .milliseconds(8), timestamp: base.addingTimeInterval(10)))
        // Second outage inside hostDown's cooldown window: the diagnosis is now
        // suppressed by its own cooldown, so if the elided hostDown had consumed
        // its cooldown too, this outage would produce no notification at all.
        await runtime.ingest(.failure(hostID: host.id, reason: .timeout, timestamp: base.addingTimeInterval(60)))
        await runtime.stop()

        let decisions = await collectDecisions(from: alertStream)
        XCTAssertTrue(decisions.contains(.hostDown(hostID: host.id)), "expected hostDown in \(decisions)")
    }

    func testRuntimeCoalescesAggregateInternetOutageAndRecoveryAlerts() async throws {
        let thresholds = LatencyThresholds(degradedMilliseconds: 100, downAfterFailures: 1)
        let hostA = HostConfig(displayName: "Cloudflare DNS", address: "1.1.1.1", thresholds: thresholds)
        let hostB = HostConfig(displayName: "Default Gateway", address: "192.168.42.1", thresholds: thresholds)
        let runtime = PingRuntime(
            hostStore: HostStore(defaultHosts: [hostA, hostB]),
            scheduler: MeasurementScheduler(probeFactory: HangingProbeFactory()),
            notificationRules: NotificationRuleSet(cooldown: .seconds(0), diagnosisSensitivity: .sensitive)
        )
        let alertStream = await runtime.alerts()
        let base = Date(timeIntervalSince1970: 11_000)

        await runtime.ingest(.failure(hostID: hostA.id, reason: .timeout, timestamp: base))
        await runtime.ingest(.failure(hostID: hostB.id, reason: .timeout, timestamp: base.addingTimeInterval(1)))
        await runtime.ingest(.success(hostID: hostA.id, latency: .milliseconds(5), timestamp: base.addingTimeInterval(2)))
        await runtime.ingest(.success(hostID: hostB.id, latency: .milliseconds(5), timestamp: base.addingTimeInterval(3)))
        await runtime.stop()

        let decisions = await collectDecisions(from: alertStream)
        let broadDownCount = decisions.filter { decision in
            [.internetLoss, .localNetworkDown, .ispPathDown, .upstreamDown].contains(decision)
        }.count
        XCTAssertEqual(broadDownCount, 1, "expected one broad outage alert in \(decisions)")
        XCTAssertEqual(decisions.filter { $0 == .pathRecovered }.count, 1, "expected one path recovery alert in \(decisions)")
        XCTAssertFalse(decisions.contains(.hostDown(hostID: hostB.id)), "expected gateway hostDown to be coalesced in \(decisions)")
        XCTAssertFalse(decisions.contains(.recovered(hostID: hostA.id)), "expected first host recovery to be coalesced in \(decisions)")
        XCTAssertFalse(decisions.contains(.recovered(hostID: hostB.id)), "expected second host recovery to be coalesced in \(decisions)")
    }

    func testRuntimeNewSoleHostDoesNotInheritRemovedOutageOwnership() async throws {
        for removal in ["disable", "delete", "reconcile", "removeStarlink", "mute"] {
            let thresholds = LatencyThresholds(degradedMilliseconds: 100, downAfterFailures: 1)
            let hostA = HostConfig(displayName: "A", address: "a.example", tier: .remoteService, method: .starlink, thresholds: thresholds)
            let hostB = HostConfig(displayName: "B", address: "b.example", tier: .remoteService, method: .starlink, thresholds: thresholds)
            let hostC = HostConfig(displayName: "C", address: "c.example", tier: .remoteService, thresholds: thresholds)
            let runtime = PingRuntime(
                hostStore: HostStore(defaultHosts: [hostA, hostB]),
                scheduler: MeasurementScheduler(probeFactory: HangingProbeFactory()),
                notificationRules: NotificationRuleSet(
                    cooldown: .zero,
                    alertTypes: [.hostDown, .recovered, .internetLoss],
                    diagnosisSensitivity: .conservative
                )
            )
            let stream = await runtime.alerts()
            let base = Date(timeIntervalSince1970: 11_100)
            await runtime.ingest(.failure(hostID: hostA.id, reason: .timeout, timestamp: base))
            await runtime.ingest(.failure(hostID: hostB.id, reason: .timeout, timestamp: base.addingTimeInterval(1)))
            await runtime.upsertHost(hostC)
            switch removal {
            case "disable", "mute":
                for var host in [hostA, hostB] {
                    if removal == "disable" { host.isEnabled = false }
                    else { host.notifications = .muted }
                    await runtime.upsertHost(host)
                }
            case "delete":
                await runtime.deleteHost(hostA.id)
                await runtime.deleteHost(hostB.id)
            case "reconcile":
                await runtime.reconcileAcceptedHostState(SharedHostStoreState(hosts: [hostC], primaryHostID: hostC.id))
            default:
                let removed = await runtime.removeStarlinkHosts()
                XCTAssertEqual(Set(removed), [hostA.id, hostB.id])
            }
            await runtime.stopMeasurements()
            await runtime.ingest(.failure(hostID: hostC.id, reason: .timeout, timestamp: base.addingTimeInterval(2)))
            await runtime.ingest(.success(hostID: hostC.id, latency: .milliseconds(5), timestamp: base.addingTimeInterval(3)))
            await runtime.stop()

            let decisions = await collectDecisions(from: stream)
            XCTAssertEqual(decisions, [
                .hostDown(hostID: hostA.id), .internetLoss,
                .hostDown(hostID: hostC.id), .recovered(hostID: hostC.id)
            ], "An unrelated host must own its down/recovery pair after \(removal): \(decisions)")
        }
    }

    func testRuntimeSurvivingOriginalHostKeepsBroadOutageRecovery() async throws {
        for removal in ["disable", "delete", "reconcile"] {
            let thresholds = LatencyThresholds(degradedMilliseconds: 100, downAfterFailures: 1)
            var hostA = HostConfig(displayName: "A", address: "a.example", thresholds: thresholds)
            let hostB = HostConfig(displayName: "B", address: "b.example", thresholds: thresholds)
            let runtime = PingRuntime(
                hostStore: HostStore(defaultHosts: [hostA, hostB]),
                scheduler: MeasurementScheduler(probeFactory: HangingProbeFactory()),
                notificationRules: NotificationRuleSet(
                    cooldown: .zero,
                    alertTypes: [.hostDown, .recovered, .internetLoss],
                    diagnosisSensitivity: .conservative
                )
            )
            let stream = await runtime.alerts()
            let base = Date(timeIntervalSince1970: 11_200)
            await runtime.ingest(.failure(hostID: hostA.id, reason: .timeout, timestamp: base))
            await runtime.ingest(.failure(hostID: hostB.id, reason: .timeout, timestamp: base.addingTimeInterval(1)))
            switch removal {
            case "disable":
                hostA.isEnabled = false
                await runtime.upsertHost(hostA)
            case "delete":
                await runtime.deleteHost(hostA.id)
            default:
                await runtime.reconcileAcceptedHostState(SharedHostStoreState(hosts: [hostB], primaryHostID: hostB.id))
            }
            await runtime.stopMeasurements()
            await runtime.ingest(.failure(hostID: hostB.id, reason: .timeout, timestamp: base.addingTimeInterval(2)))
            await runtime.ingest(.success(hostID: hostB.id, latency: .milliseconds(5), timestamp: base.addingTimeInterval(3)))
            await runtime.stop()

            let decisions = await collectDecisions(from: stream)
            XCTAssertEqual(decisions, [.hostDown(hostID: hostA.id), .internetLoss, .pathRecovered],
                           "The original remaining participant must retain one broad recovery after \(removal).")
        }
    }

    func testRuntimePartialRecoveryDoesNotTurnAnOutageIntoASuppressingTierDiagnosis() async {
        await checkRepeatedOutageAfterPartialRecovery(cooldown: .zero, expectedLossAlerts: 2)
        await checkRepeatedOutageAfterPartialRecovery(cooldown: .seconds(300), expectedLossAlerts: 1)
    }

    private func checkRepeatedOutageAfterPartialRecovery(cooldown: Duration, expectedLossAlerts: Int) async {
        let thresholds = LatencyThresholds(degradedMilliseconds: 100, downAfterFailures: 1)
        let service = HostConfig(displayName: "Service", address: "service.example", tier: .remoteService, thresholds: thresholds)
        let upstream = HostConfig(displayName: "DNS", address: "1.1.1.1", tier: .upstream, thresholds: thresholds)
        let clock = TestMonotonicClock()
        let runtime = PingRuntime(
            hostStore: HostStore(defaultHosts: [service, upstream]),
            scheduler: MeasurementScheduler(probeFactory: HangingProbeFactory()),
            notificationRules: NotificationRuleSet(cooldown: cooldown, diagnosisSensitivity: .sensitive),
            alertClock: { clock.now }
        )
        let stream = await runtime.alerts()
        let now = Date(timeIntervalSince1970: 11_000)
        await runtime.ingest(.failure(hostID: service.id, reason: .timeout, timestamp: now))
        await runtime.ingest(.failure(hostID: upstream.id, reason: .timeout, timestamp: now.addingTimeInterval(1)))
        await runtime.ingest(.success(hostID: service.id, latency: .milliseconds(5), timestamp: now.addingTimeInterval(2)))
        await runtime.ingest(.failure(hostID: service.id, reason: .timeout, timestamp: now.addingTimeInterval(3)))
        // Remain offline beyond the cooldown. A repeated sample is not a
        // new threshold crossing, so it must not trigger a reminder.
        clock.advance(by: .seconds(301))
        await runtime.ingest(.failure(hostID: service.id, reason: .timeout, timestamp: now.addingTimeInterval(304)))
        await runtime.ingest(.success(hostID: upstream.id, latency: .milliseconds(5), timestamp: now.addingTimeInterval(305)))
        await runtime.ingest(.success(hostID: service.id, latency: .milliseconds(5), timestamp: now.addingTimeInterval(306)))
        await runtime.stop()
        let decisions = await collectDecisions(from: stream)
        XCTAssertEqual(decisions.filter { $0 == .internetLoss }.count, expectedLossAlerts, "\(decisions)")
        XCTAssertEqual(decisions.filter { $0 == .pathRecovered }.count, 1, "\(decisions)")
        XCTAssertFalse(decisions.contains(.upstreamDown), "\(decisions)")
    }

    func testDisablingAggregateAlertsPreservesIndependentTierRecovery() {
        let hosts = ["a", "b"].map { HostConfig(displayName: $0, address: $0 + ".example") }
        var rules = NotificationRuleSet(alertTypes: [.internetLoss, .ispPathDown, .recovered])
        var health = Dictionary(uniqueKeysWithValues: hosts.map { host in
            var state = HostHealth(hostID: host.id, thresholds: host.thresholds)
            state.ingest(.failure(hostID: host.id, reason: .timeout))
            return (host.id, state)
        })
        var coordinator = BroadOutageAlertCoordinator()
        guard case .internetLoss = coordinator.aggregateCandidate(hosts: hosts, healthByHost: health, rules: rules)
            else { return XCTFail("Expected aggregate loss") }
        // Internet-loss cooldown suppressed the aggregate. The tier diagnosis
        // was delivered and still owns a recovery when settings change.
        coordinator.recordDelivered(.ispPathDown, hosts: hosts, healthByHost: health)
        let original = coordinator.pathOutageID
        XCTAssertNotNil(original)
        rules.alertTypes.remove(.internetLoss)
        XCTAssertNil(coordinator.aggregateCandidate(hosts: hosts, healthByHost: health, rules: rules))
        for host in hosts {
            health[host.id]?.ingest(.success(hostID: host.id, latency: .milliseconds(10)))
        }
        XCTAssertNil(coordinator.aggregateCandidate(hosts: hosts, healthByHost: health, rules: rules))
        XCTAssertEqual(coordinator.pathOutageID, original)
        XCTAssertEqual(coordinator.pathRecoveredAlertIfNeeded(rules: rules), .pathRecovered)
        XCTAssertNil(coordinator.pathOutageID)
        XCTAssertNil(coordinator.pathRecoveredAlertIfNeeded(rules: rules))
    }

    func testDisablingAggregateAlertsReleasesNewHostDownDuringOutage() {
        let hosts = ["A", "B", "C", "D"].map { HostConfig(displayName: $0, address: "\($0).example") }
        var rules = NotificationRuleSet(cooldown: .zero, alertTypes: [.internetLoss, .hostDown])
        rules.internetLossFailureRatio = 0.75
        let last = hosts[3]
        var health = Dictionary(uniqueKeysWithValues: hosts.map { host in
            var state = HostHealth(hostID: host.id, thresholds: host.thresholds)
            state.ingest(host.id == last.id ? .success(hostID: host.id, latency: .milliseconds(10))
                : .failure(hostID: host.id, reason: .timeout))
            return (host.id, state)
        })
        var coordinator = BroadOutageAlertCoordinator()
        guard case .internetLoss = coordinator.aggregateCandidate(hosts: hosts, healthByHost: health, rules: rules)
            else { return XCTFail("Expected aggregate loss") }
        coordinator.recordDelivered(.internetLoss, hosts: hosts, healthByHost: health)
        rules.alertTypes.remove(.internetLoss)
        health[last.id]?.ingest(.failure(hostID: last.id, reason: .timeout))
        XCTAssertNil(coordinator.aggregateCandidate(hosts: hosts, healthByHost: health, rules: rules))
        XCTAssertFalse(coordinator.shouldSuppressTransition(.hostDown(hostID: last.id), diagnosisAlert: nil, aggregateAlert: nil))
    }

    func testPartialRecoveryAllowsIndependentPathFailureAndAnotherAggregateOutage() {
        let hosts = ["A", "B", "C"].map { HostConfig(displayName: $0, address: "\($0).example") }
        let rules = NotificationRuleSet(cooldown: .zero)
        var health = Dictionary(uniqueKeysWithValues: hosts.map { host in
            var state = HostHealth(hostID: host.id, thresholds: host.thresholds)
            state.ingest(.failure(hostID: host.id, reason: .timeout))
            return (host.id, state)
        })
        var coordinator = BroadOutageAlertCoordinator()
        func observe() -> BroadOutageAggregateCandidate? {
            coordinator.aggregateCandidate(hosts: hosts, healthByHost: health, rules: rules)
        }
        guard case .internetLoss = observe() else { return XCTFail("Expected aggregate loss") }
        coordinator.recordDelivered(.internetLoss, hosts: hosts, healthByHost: health)
        for host in hosts.dropFirst() {
            health[host.id]?.ingest(.success(hostID: host.id, latency: .milliseconds(3)))
            XCTAssertNil(observe())
            XCTAssertTrue(coordinator.isPathAlertActive)
        }
        health[hosts[1].id]?.ingest(.failure(hostID: hosts[1].id, reason: .timeout))
        XCTAssertNil(observe())
        XCTAssertFalse(coordinator.isPathAlertActive)
        coordinator.recordDelivered(.ispPathDown, hosts: hosts, healthByHost: health)
        health[hosts[2].id]?.ingest(.failure(hostID: hosts[2].id, reason: .timeout))
        guard case .internetLoss = observe() else { return XCTFail("New aggregate outage was suppressed") }
    }

    func testPersistentHostFailureDoesNotMaskTheNextBroadOutage() {
        let a = HostConfig(displayName: "A", address: "a.example")
        let b = HostConfig(displayName: "B", address: "b.example")
        let hosts = [a, b]
        var health = Dictionary(uniqueKeysWithValues: hosts.map {
            ($0.id, HostHealth(hostID: $0.id, thresholds: $0.thresholds))
        })
        var coordinator = BroadOutageAlertCoordinator()
        let rules = NotificationRuleSet(cooldown: .zero)
        health[b.id]?.ingest(.failure(hostID: b.id, reason: .timeout))
        for _ in 0..<2 {
            health[a.id]?.ingest(.failure(hostID: a.id, reason: .timeout))
            guard case .internetLoss = coordinator.aggregateCandidate(hosts: hosts, healthByHost: health, rules: rules) else {
                return XCTFail("A fresh threshold crossing must be detected even when B never recovered.")
            }
            coordinator.recordDelivered(.internetLoss, hosts: hosts, healthByHost: health)
            health[a.id]?.ingest(.success(hostID: a.id, latency: .milliseconds(8)))
            XCTAssertNil(coordinator.aggregateCandidate(hosts: hosts, healthByHost: health, rules: rules))
            XCTAssertFalse(coordinator.shouldSuppressTransition(.hostDown(hostID: a.id), diagnosisAlert: nil, aggregateAlert: nil))
        }
        health[b.id]?.ingest(.success(hostID: b.id, latency: .milliseconds(7)))
        XCTAssertEqual(coordinator.aggregateCandidate(hosts: hosts, healthByHost: health, rules: rules), .pathRecovered)
        XCTAssertNil(coordinator.aggregateCandidate(hosts: hosts, healthByHost: health, rules: rules))
    }

    func testBroadOutageRetiresDisjointOwnershipBeforeCountAndMissingSampleReturns() {
        let thresholds = LatencyThresholds(degradedMilliseconds: 100, downAfterFailures: 1)
        let hostA = HostConfig(displayName: "A", address: "a.example", thresholds: thresholds)
        let hostB = HostConfig(displayName: "B", address: "b.example", thresholds: thresholds)
        let hostC = HostConfig(displayName: "C", address: "c.example", thresholds: thresholds)
        let hostD = HostConfig(displayName: "D", address: "d.example", thresholds: thresholds)
        func down(_ host: HostConfig) -> HostHealth {
            var health = HostHealth(hostID: host.id, thresholds: thresholds)
            health.ingest(.failure(hostID: host.id, reason: .timeout))
            return health
        }
        let health = [hostA.id: down(hostA), hostB.id: down(hostB), hostC.id: down(hostC)]
        for delivered in [false, true] {
            for currentHosts in [[], [hostC], [hostC, hostD]] {
                var coordinator = BroadOutageAlertCoordinator()
                guard case .internetLoss = coordinator.aggregateCandidate(hosts: [hostA, hostB], healthByHost: health, rules: NotificationRuleSet()) else {
                    XCTFail("The fixture must first detect the original outage.")
                    continue
                }
                if delivered {
                    coordinator.recordDelivered(.internetLoss, hosts: [hostA, hostB], healthByHost: health)
                }
                // D has no sample: cleanup must precede both early returns.
                XCTAssertNil(coordinator.aggregateCandidate(hosts: currentHosts, healthByHost: health, rules: NotificationRuleSet()))
                XCTAssertFalse(coordinator.isPathAlertActive)
                if currentHosts.isEmpty {
                    XCTAssertNil(coordinator.aggregateCandidate(hosts: [hostC], healthByHost: health, rules: NotificationRuleSet()))
                }
                XCTAssertFalse(coordinator.shouldSuppressTransition(.hostDown(hostID: hostC.id), diagnosisAlert: nil, aggregateAlert: nil))
                XCTAssertNil(coordinator.pathRecoveredAlertIfNeeded(rules: NotificationRuleSet()))
            }
        }
    }

    func testSuppressedNewHostDoesNotBecomeAnOriginalOutageParticipant() {
        let thresholds = LatencyThresholds(degradedMilliseconds: 100, downAfterFailures: 1)
        let hosts = ["A", "B", "C"].map { HostConfig(displayName: $0, address: "\($0).example", thresholds: thresholds) }
        let health = Dictionary(uniqueKeysWithValues: hosts.map { host in
            var value = HostHealth(hostID: host.id, thresholds: thresholds)
            value.ingest(.failure(hostID: host.id, reason: .timeout))
            return (host.id, value)
        })
        var coordinator = BroadOutageAlertCoordinator()
        coordinator.recordDelivered(.internetLoss, hosts: Array(hosts.prefix(2)), healthByHost: health)
        XCTAssertNil(coordinator.aggregateCandidate(hosts: hosts, healthByHost: health, rules: NotificationRuleSet()))
        XCTAssertTrue(coordinator.shouldSuppressTransition(.hostDown(hostID: hosts[2].id), diagnosisAlert: nil, aggregateAlert: nil))

        XCTAssertNil(coordinator.aggregateCandidate(hosts: [hosts[2]], healthByHost: health, rules: NotificationRuleSet()))
        XCTAssertFalse(coordinator.isPathAlertActive)
        XCTAssertNil(coordinator.pathRecoveredAlertIfNeeded(rules: NotificationRuleSet()))
        XCTAssertTrue(coordinator.shouldSuppressTransition(.recovered(hostID: hosts[2].id), diagnosisAlert: nil, aggregateAlert: nil),
                      "Retiring old ownership must retain the pairing for C's already-elided down edge.")
    }

    func testBroadDiagnosisOwnershipKeepsAffectedOriginalHostButNotUnsampledHost() {
        let thresholds = LatencyThresholds(degradedMilliseconds: 100, downAfterFailures: 1)
        let hostA = HostConfig(displayName: "A", address: "a.example", thresholds: thresholds)
        let hostB = HostConfig(displayName: "B", address: "b.example", thresholds: thresholds)
        let hostC = HostConfig(displayName: "Unsampled", address: "c.example", thresholds: thresholds)
        for decision in [AlertDecision.localNetworkDown, .ispPathDown, .upstreamDown, .pathDegraded(tier: .upstream)] {
            let health = Dictionary(uniqueKeysWithValues: [hostA, hostB].map { host in
                var value = HostHealth(hostID: host.id, thresholds: thresholds)
                value.ingest(decision == .pathDegraded(tier: .upstream)
                    ? .success(hostID: host.id, latency: .milliseconds(200))
                    : .failure(hostID: host.id, reason: .timeout))
                return (host.id, value)
            })
            var original = BroadOutageAlertCoordinator()
            original.recordDelivered(decision, hosts: [hostA, hostB, hostC], healthByHost: health)
            XCTAssertNil(original.aggregateCandidate(hosts: [hostB], healthByHost: health, rules: NotificationRuleSet()))
            XCTAssertTrue(original.isPathAlertActive, "A degraded original host also owns the broad recovery.")
            var healthyB = HostHealth(hostID: hostB.id, thresholds: thresholds)
            healthyB.ingest(.success(hostID: hostB.id, latency: .milliseconds(5)))
            XCTAssertNil(original.aggregateCandidate(hosts: [hostB], healthByHost: [hostB.id: healthyB], rules: NotificationRuleSet()))
            XCTAssertEqual(original.pathRecoveredAlertIfNeeded(rules: NotificationRuleSet()), .pathRecovered)
            XCTAssertNil(original.pathRecoveredAlertIfNeeded(rules: NotificationRuleSet()))

            var unrelated = BroadOutageAlertCoordinator()
            unrelated.recordDelivered(decision, hosts: [hostA, hostB, hostC], healthByHost: health)
            XCTAssertNil(unrelated.aggregateCandidate(hosts: [hostC], healthByHost: health, rules: NotificationRuleSet()))
            XCTAssertFalse(unrelated.isPathAlertActive, "A configured host without outage evidence must not inherit ownership.")
        }
    }

    func testPathAlertFlagClearsOnObservedRecoveryEvenWhenRecoveryNotDeliverable() {
        let thresholds = LatencyThresholds(degradedMilliseconds: 100, downAfterFailures: 1)
        let hostA = HostConfig(displayName: "A", address: "a.example", thresholds: thresholds)
        let hostB = HostConfig(displayName: "B", address: "b.example", thresholds: thresholds)
        let hosts = [hostA, hostB]
        func health(host: HostConfig, success: Bool) -> HostHealth {
            var value = HostHealth(hostID: host.id, thresholds: thresholds)
            value.ingest(success
                ? .success(hostID: host.id, latency: .milliseconds(5))
                : .failure(hostID: host.id, reason: .timeout))
            return value
        }
        let downHealth = [hostA.id: health(host: hostA, success: false), hostB.id: health(host: hostB, success: false)]

        var coordinator = BroadOutageAlertCoordinator()
        coordinator.recordDelivered(.internetLoss, hosts: hosts, healthByHost: downHealth)
        XCTAssertTrue(coordinator.isPathAlertActive)

        // Recovery observed while recovery notifications are disabled (the
        // aggregate candidate sees every host reachable first): no alert is
        // emitted, but the flags must still clear. Previously pathAlertActive
        // stayed set forever, suppressing every alert for the next outage
        // after the user re-enabled rules mid-outage.
        let rulesNoRecovery = NotificationRuleSet(notifyOnRecovery: false)
        let upHealth = [hostA.id: health(host: hostA, success: true), hostB.id: health(host: hostB, success: true)]
        XCTAssertNil(coordinator.aggregateCandidate(hosts: hosts, healthByHost: upHealth, rules: rulesNoRecovery))
        XCTAssertNil(coordinator.pathRecoveredAlertIfNeeded(rules: rulesNoRecovery))
        XCTAssertFalse(coordinator.isPathAlertActive)

        let candidate = coordinator.aggregateCandidate(hosts: hosts, healthByHost: downHealth, rules: NotificationRuleSet())
        guard case let .internetLoss(results) = candidate else {
            return XCTFail("expected internetLoss candidate for the next outage, got \(String(describing: candidate))")
        }
        XCTAssertEqual(Set(results.map(\.hostID)), [hostA.id, hostB.id])
    }

    func testBroadOutageIgnoresEnabledUnsupportedMethodHost() throws {
        let thresholds = LatencyThresholds(degradedMilliseconds: 100, downAfterFailures: 1)
        let hostA = HostConfig(displayName: "A", address: "a.example", thresholds: thresholds)
        let hostB = HostConfig(displayName: "B", address: "b.example", thresholds: thresholds)
        let future = HostConfig(displayName: "Future", address: "future.example", method: .tcp, port: 443)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(future)) as? [String: Any])
        object["method"] = "quic"
        let foreign = try JSONDecoder().decode(
            HostConfig.self,
            from: JSONSerialization.data(withJSONObject: object)
        )
        var downHealth: [UUID: HostHealth] = [:]
        for host in [hostA, hostB] {
            var health = HostHealth(hostID: host.id, thresholds: thresholds)
            health.ingest(.failure(hostID: host.id, reason: .timeout))
            downHealth[host.id] = health
        }
        var coordinator = BroadOutageAlertCoordinator()
        let rules = NotificationRuleSet(alertTypes: [.internetLoss])

        let candidate = coordinator.aggregateCandidate(
            hosts: [hostA, hostB, foreign],
            healthByHost: downHealth,
            rules: rules
        )

        guard case let .internetLoss(results) = candidate else {
            return XCTFail("expected internetLoss candidate, got \(String(describing: candidate))")
        }
        XCTAssertEqual(Set(results.map(\.hostID)), [hostA.id, hostB.id])
    }

    func testNotificationRuleSetClampsCooldownAndLatencyThresholdEverywhere() throws {
        XCTAssertEqual(NotificationRuleSet(cooldown: .seconds(-5)).cooldown, .zero)
        XCTAssertEqual(NotificationRuleSet(cooldown: .seconds(999_999)).cooldown, .seconds(86_400))
        XCTAssertEqual(NotificationRuleSet(latencyThreshold: .zero).latencyThreshold, .milliseconds(1))
        XCTAssertEqual(NotificationRuleSet(latencyThreshold: .seconds(-1)).latencyThreshold, .milliseconds(1))

        var rules = NotificationRuleSet()
        rules.cooldown = .seconds(-10)
        XCTAssertEqual(rules.cooldown, .zero)
        rules.latencyThreshold = .zero
        XCTAssertEqual(rules.latencyThreshold, .milliseconds(1))

        var object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(NotificationRuleSet())) as! [String: Any]
        object["cooldown"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(Duration.seconds(-30)))
        object["latencyThreshold"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(Duration.zero))
        let decoded = try JSONDecoder().decode(
            NotificationRuleSet.self,
            from: JSONSerialization.data(withJSONObject: object)
        )
        XCTAssertEqual(decoded.cooldown, .zero)
        XCTAssertEqual(decoded.latencyThreshold, .milliseconds(1))
    }

    func testHighLatencyAlertDoesNotRefireEverySampleAtZeroCooldown() {
        let host = HostConfig(displayName: "Slow", address: "slow.example")
        var engine = AlertDecisionEngine(rules: NotificationRuleSet(
            cooldown: .zero,
            latencyThreshold: .milliseconds(100),
            highLatencyConsecutiveSamples: 2
        ))
        func slowResult(at seconds: TimeInterval) -> PingResult {
            .success(hostID: host.id, latency: .milliseconds(500), timestamp: Date(timeIntervalSince1970: seconds))
        }
        func candidate(at seconds: TimeInterval) -> AlertDecisionEngine.TransitionAlertCandidate? {
            engine.transitionAlertCandidate(
                result: slowResult(at: seconds),
                previousStatus: .healthy,
                currentStatus: .degraded
            )
        }

        XCTAssertNil(candidate(at: 0))
        let fired = candidate(at: 1)
        XCTAssertEqual(fired?.type, .highLatency)
        if let fired { engine.commit(fired) }
        // Streak was reset by the commit: one more slow sample must not refire.
        XCTAssertNil(candidate(at: 2))
        XCTAssertEqual(candidate(at: 3)?.type, .highLatency)
    }

    func testCooldownDefersSecondOngoingOutageUntilNextEligibleSample() async {
        let thresholds = LatencyThresholds(degradedMilliseconds: 100, downAfterFailures: 1)
        let a = HostConfig(displayName: "A", address: "a.example", thresholds: thresholds)
        let b = HostConfig(displayName: "B", address: "b.example", thresholds: thresholds)
        let clock = TestMonotonicClock()
        let runtime = PingRuntime(
            hostStore: HostStore(defaultHosts: [a, b]),
            scheduler: MeasurementScheduler(probeFactory: HangingProbeFactory()),
            notificationRules: NotificationRuleSet(cooldown: .seconds(300), alertTypes: [.internetLoss]),
            alertClock: { clock.now }
        )
        let stream = await runtime.alerts()
        var previous = 0
        for second in [0, 10, 60, 299, 301, 650] {
            clock.advance(by: .seconds(second - previous))
            previous = second
            let now = Date(timeIntervalSince1970: 10_000 + Double(second))
            for host in [a, b] {
                await runtime.ingest(second == 10
                    ? .success(hostID: host.id, latency: .milliseconds(1), timestamp: now)
                    : .failure(hostID: host.id, reason: .timeout, timestamp: now))
            }
        }
        await runtime.stop()
        let decisions = await collectDecisions(from: stream)
        XCTAssertEqual(decisions.filter { $0 == .internetLoss }.count, 2)
    }

    func testNewEndpointCanRecoverAfterSharingAnEarlierOutage() async {
        let thresholds = LatencyThresholds(degradedMilliseconds: 100, downAfterFailures: 1)
        let a = HostConfig(displayName: "A", address: "a.example", thresholds: thresholds)
        var b = HostConfig(displayName: "B", address: "b.example", thresholds: thresholds)
        let runtime = PingRuntime(
            hostStore: HostStore(defaultHosts: [a, b]),
            scheduler: MeasurementScheduler(probeFactory: HangingProbeFactory()),
            notificationRules: NotificationRuleSet(cooldown: .zero, alertTypes: [.internetLoss])
        )
        let stream = await runtime.alerts()
        await runtime.ingest(.failure(hostID: a.id, reason: .timeout))
        await runtime.ingest(.failure(hostID: b.id, reason: .timeout))
        b.address = "replacement.example"
        await runtime.upsertHost(b)
        await runtime.ingest(.success(hostID: a.id, latency: .milliseconds(5)))
        await runtime.ingest(.success(hostID: b.id, latency: .milliseconds(5)))
        await runtime.updateNotificationRules(NotificationRuleSet(
            cooldown: .zero, alertTypes: [.hostDown, .recovered], notifyOnRecovery: true
        ))
        await runtime.ingest(.failure(hostID: b.id, reason: .timeout))
        await runtime.ingest(.success(hostID: b.id, latency: .milliseconds(5)))
        await runtime.stop()
        let decisions = await collectDecisions(from: stream)
        XCTAssertTrue(decisions.contains(.internetLoss))
        XCTAssertEqual(Array(decisions.suffix(2)), [.hostDown(hostID: b.id), .recovered(hostID: b.id)])
    }

    func testRuntimeRepeatInternetOutageInsideCooldownStillSuppressesHostDownTransitions() async throws {
        let thresholds = LatencyThresholds(degradedMilliseconds: 100, downAfterFailures: 1)
        let hostA = HostConfig(displayName: "Cloudflare DNS", address: "1.1.1.1", thresholds: thresholds)
        let hostB = HostConfig(displayName: "Google DNS", address: "8.8.8.8", thresholds: thresholds)
        let runtime = PingRuntime(
            hostStore: HostStore(defaultHosts: [hostA, hostB]),
            scheduler: MeasurementScheduler(probeFactory: HangingProbeFactory()),
            notificationRules: NotificationRuleSet(
                cooldown: .seconds(300),
                alertTypes: [.hostDown, .recovered, .internetLoss],
                diagnosisSensitivity: .conservative
            )
        )
        let alertStream = await runtime.alerts()
        let base = Date(timeIntervalSince1970: 11_500)

        await runtime.ingest(.failure(hostID: hostA.id, reason: .timeout, timestamp: base))
        await runtime.ingest(.failure(hostID: hostB.id, reason: .timeout, timestamp: base.addingTimeInterval(1)))
        await runtime.ingest(.success(hostID: hostA.id, latency: .milliseconds(5), timestamp: base.addingTimeInterval(10)))
        await runtime.ingest(.success(hostID: hostB.id, latency: .milliseconds(5), timestamp: base.addingTimeInterval(11)))
        await runtime.ingest(.failure(hostID: hostA.id, reason: .timeout, timestamp: base.addingTimeInterval(60)))
        await runtime.ingest(.failure(hostID: hostB.id, reason: .timeout, timestamp: base.addingTimeInterval(61)))
        await runtime.stop()

        let decisions = await collectDecisions(from: alertStream)
        XCTAssertEqual(decisions.filter { $0 == .internetLoss }.count, 1, "expected cooldown to suppress the repeated broad alert in \(decisions)")
        XCTAssertEqual(
            decisions.filter {
                if case .hostDown = $0 { return true }
                return false
            },
            [.hostDown(hostID: hostA.id)],
            "expected only the pre-aggregate first-host edge, not a new host alert from the cooldown-suppressed outage: \(decisions)"
        )
    }

    func testRuntimeDoesNotSuppressHostTransitionsWhenBroadAlertTypeIsDisabled() async throws {
        let thresholds = LatencyThresholds(degradedMilliseconds: 100, downAfterFailures: 1)
        let hostA = HostConfig(displayName: "Cloudflare DNS", address: "1.1.1.1", thresholds: thresholds)
        let hostB = HostConfig(displayName: "Google DNS", address: "8.8.8.8", thresholds: thresholds)
        let runtime = PingRuntime(
            hostStore: HostStore(defaultHosts: [hostA, hostB]),
            scheduler: MeasurementScheduler(probeFactory: HangingProbeFactory()),
            notificationRules: NotificationRuleSet(
                cooldown: .seconds(0),
                alertTypes: [.hostDown, .recovered],
                diagnosisSensitivity: .sensitive
            )
        )
        let alertStream = await runtime.alerts()
        let base = Date(timeIntervalSince1970: 12_000)

        await runtime.ingest(PingResult.failure(hostID: hostA.id, reason: .timeout, timestamp: base))
        await runtime.ingest(PingResult.failure(hostID: hostB.id, reason: .timeout, timestamp: base.addingTimeInterval(1)))
        await runtime.stop()

        let decisions = await collectDecisions(from: alertStream)
        XCTAssertTrue(decisions.contains(AlertDecision.hostDown(hostID: hostA.id)), "expected host A down alert in \(decisions)")
        XCTAssertTrue(decisions.contains(AlertDecision.hostDown(hostID: hostB.id)), "expected host B down alert in \(decisions)")
        XCTAssertFalse(decisions.contains(AlertDecision.internetLoss), "expected disabled broad alert type to stay silent in \(decisions)")
    }

    func testRuntimeHoldsAlertsProducedBeforeAnySubscriber() async throws {
        let host = HostConfig(
            displayName: "Example",
            address: "example.com",
            thresholds: LatencyThresholds(degradedMilliseconds: 100, downAfterFailures: 1)
        )
        let runtime = PingRuntime(
            hostStore: HostStore(defaultHosts: [host]),
            scheduler: MeasurementScheduler(probeFactory: HangingProbeFactory())
        )

        // An outage present at launch can produce its alert before the UI's
        // alerts() subscription reaches the actor. The decision engine has
        // already committed its cooldown and edge state, so the event must be
        // held for the first subscriber, not dropped.
        await runtime.ingest(.failure(hostID: host.id, reason: .timeout))

        let alertStream = await runtime.alerts()
        await runtime.stop()

        let decisions = await collectDecisions(from: alertStream)
        XCTAssertEqual(decisions, [.remoteServiceDown(hostIDs: [host.id])])
    }

    func testRuntimeSuppressedMutedDiagnosisDoesNotConsumeCooldown() async throws {
        let thresholds = LatencyThresholds(degradedMilliseconds: 100, downAfterFailures: 1)
        let muted = HostConfig(displayName: "Muted", address: "muted.example", thresholds: thresholds, notifications: .muted)
        let other = HostConfig(displayName: "Other", address: "other.example", thresholds: thresholds)
        let runtime = PingRuntime(
            hostStore: HostStore(defaultHosts: [muted, other]),
            scheduler: MeasurementScheduler(probeFactory: HangingProbeFactory()),
            notificationRules: NotificationRuleSet(diagnosisSensitivity: .sensitive)
        )
        let alertStream = await runtime.alerts()
        let base = Date(timeIntervalSince1970: 8_000)

        // The muted host's outage produces an all-muted diagnosis that is never
        // delivered; it must not consume the .remoteServiceDown cooldown.
        await runtime.ingest(.failure(hostID: muted.id, reason: .timeout, timestamp: base))
        await runtime.ingest(.success(hostID: other.id, latency: .milliseconds(8), timestamp: base.addingTimeInterval(1)))
        // 60s later (well inside the 300s cooldown) the unmuted host fails too.
        await runtime.ingest(.failure(hostID: other.id, reason: .timeout, timestamp: base.addingTimeInterval(60)))
        await runtime.stop()

        let decisions = await collectDecisions(from: alertStream)
        XCTAssertEqual(decisions, [.remoteServiceDown(hostIDs: [muted.id, other.id])])
    }

    func testRuntimeCanPauseMeasurementsWithoutClosingSnapshots() async throws {
        let host = HostConfig(displayName: "Example", address: "example.com")
        let runtime = PingRuntime(
            hostStore: HostStore(defaultHosts: [host]),
            scheduler: MeasurementScheduler(probeFactory: CountingProbeFactory(result: .success(hostID: host.id, latency: .milliseconds(9))))
        )
        let stream = await runtime.snapshots()
        var iterator = stream.makeAsyncIterator()
        _ = await iterator.next()

        await runtime.stopMeasurements()
        let nextSnapshot = await iterator.next()
        let snapshotAfterPause = try XCTUnwrap(nextSnapshot)

        XCTAssertEqual(snapshotAfterPause.hosts, [host])
        await runtime.stop()
    }

    func testRuntimeDeallocatesWhenOwnerReleasesItWhileResultStreamIsOpen() async {
        weak var weakRuntime: PingRuntime?

        do {
            var runtime: PingRuntime? = PingRuntime(
                hostStore: HostStore(defaultHosts: []),
                scheduler: MeasurementScheduler(probeFactory: HangingProbeFactory())
            )
            weakRuntime = runtime
            await runtime?.start()
            runtime = nil
        }

        for _ in 0..<100 where weakRuntime != nil {
            await Task.yield()
        }
        XCTAssertNil(weakRuntime, "the result-ingest task must not keep its owning runtime alive")
    }

    func testRuntimeClearsSamplesWhenHostEndpointChanges() async throws {
        let host = HostConfig(displayName: "Default Gateway", address: "192.168.1.1", method: .tcp, port: 80)
        let runtime = PingRuntime(
            hostStore: HostStore(defaultHosts: [host]),
            scheduler: MeasurementScheduler(probeFactory: HangingProbeFactory())
        )
        await runtime.ingest(.success(hostID: host.id, latency: .milliseconds(7)).withHostMetadata(from: host))

        var updated = host
        updated.address = "192.168.4.1"
        await runtime.upsertHost(updated)
        let stream = await runtime.snapshots()
        var iterator = stream.makeAsyncIterator()
        let nextSnapshot = await iterator.next()
        let snapshot = try XCTUnwrap(nextSnapshot)

        XCTAssertEqual(snapshot.primaryHost?.address, "192.168.4.1")
        XCTAssertNil(snapshot.primaryHealth?.latestResult)
        XCTAssertEqual(snapshot.primarySeries?.samples, [])
        await runtime.stop()
    }

    func testRuntimeColorOnlyEditDoesNotRestartActiveProbeGeneration() async throws {
        let host = HostConfig(displayName: "Edge", address: "edge.example")
        let tracker = ProbeCancellationTracker()
        let runtime = PingRuntime(
            hostStore: HostStore(defaultHosts: [host]),
            scheduler: MeasurementScheduler(probeFactory: CancellationTrackingProbeFactory(tracker: tracker))
        )
        await runtime.start()
        try await tracker.waitUntilMeasurementStarts()

        var recolored = host
        recolored.displayColor = HostDisplayColor(red: 0.2, green: 0.4, blue: 0.8)
        await runtime.upsertHost(recolored)

        let cancellationCount = await tracker.cancellationCount
        XCTAssertEqual(cancellationCount, 0)
        let stream = await runtime.snapshots()
        var iterator = stream.makeAsyncIterator()
        let emittedSnapshot = await iterator.next()
        let snapshot = try XCTUnwrap(emittedSnapshot)
        XCTAssertEqual(snapshot.primaryHost?.displayColor, recolored.displayColor)
        await runtime.stop()
    }

    func testRuntimeReconcilesAcceptedRemoteColorWithoutProbeRestartOrSampleLoss() async throws {
        let host = HostConfig(displayName: "Edge", address: "edge.example")
        let tracker = ProbeCancellationTracker()
        let runtime = PingRuntime(
            hostStore: HostStore(defaultHosts: [host], primaryHostID: host.id),
            scheduler: MeasurementScheduler(probeFactory: CancellationTrackingProbeFactory(tracker: tracker))
        )
        let retainedSample = PingResult.success(
            hostID: host.id,
            latency: .milliseconds(17),
            timestamp: Date(timeIntervalSince1970: 1_000)
        )
        await runtime.ingest(retainedSample)
        await runtime.start()
        try await tracker.waitUntilMeasurementStarts()
        var remote = host
        remote.displayColor = HostDisplayColor(red: 0.18, green: 0.46, blue: 0.79)

        await runtime.reconcileAcceptedHostState(
            SharedHostStoreState(hosts: [remote], primaryHostID: host.id)
        )

        let reconciledStream = await runtime.snapshots()
        var iterator = reconciledStream.makeAsyncIterator()
        let maybeReconciled = await iterator.next()
        let reconciled = try XCTUnwrap(maybeReconciled)
        XCTAssertEqual(reconciled.primaryHost, remote)
        XCTAssertEqual(reconciled.primarySeries?.samples, [retainedSample])
        let cancellationCountAfterRemoteEdit = await tracker.cancellationCount
        XCTAssertEqual(cancellationCountAfterRemoteEdit, 0)

        var unrelatedLocalEdit = try XCTUnwrap(reconciled.primaryHost)
        unrelatedLocalEdit.notifications = .muted
        await runtime.upsertHost(unrelatedLocalEdit)
        let editedStream = await runtime.snapshots()
        var editedIterator = editedStream.makeAsyncIterator()
        let maybeAfterLocalEdit = await editedIterator.next()
        let afterLocalEdit = try XCTUnwrap(maybeAfterLocalEdit)
        XCTAssertEqual(afterLocalEdit.primaryHost?.displayColor, remote.displayColor)
        XCTAssertEqual(afterLocalEdit.primaryHost?.notifications, .muted)
        XCTAssertEqual(afterLocalEdit.primarySeries?.samples, [retainedSample])
        let cancellationCountAfterLocalEdit = await tracker.cancellationCount
        XCTAssertEqual(cancellationCountAfterLocalEdit, 0)
        await runtime.stop()
    }

    func testRuntimeEveryProbeEditRestartsActiveProbeGeneration() async throws {
        let edits: [(String, (inout HostConfig) -> Void)] = [
            ("address", { $0.address = "other.example" }),
            ("method", { $0.method = .udp }),
            ("port", { $0.port = 8443 }),
            ("interval", { $0.interval = .seconds(5) }),
            ("timeout", { $0.timeout = .seconds(3) }),
            ("thresholds", { $0.thresholds = LatencyThresholds(degradedMilliseconds: 250, downAfterFailures: 4) }),
        ]

        for (field, edit) in edits {
            let host = HostConfig(displayName: "Edge", address: "edge.example")
            let tracker = ProbeCancellationTracker()
            let runtime = PingRuntime(
                hostStore: HostStore(defaultHosts: [host]),
                scheduler: MeasurementScheduler(probeFactory: CancellationTrackingProbeFactory(tracker: tracker))
            )
            await runtime.start()
            try await tracker.waitUntilMeasurementStarts()

            var edited = host
            edit(&edited)
            await runtime.upsertHost(edited)

            let cancellationCount = await tracker.cancellationCount
            XCTAssertEqual(cancellationCount, 1, "\(field) must restart the probe generation")
            await runtime.stop()
        }
    }

    func testRuntimeDeletingPrimaryHostSelectsFallbackAndClearsSamples() async throws {
        let gateway = HostConfig(displayName: "Default Gateway", address: "192.168.101.1", method: .tcp, port: 80)
        let starlink = HostConfig.defaultStarlinkDish
        let runtime = PingRuntime(
            hostStore: HostStore(defaultHosts: [gateway, starlink], primaryHostID: starlink.id),
            scheduler: MeasurementScheduler(probeFactory: CountingProbeFactory(result: .success(hostID: gateway.id, latency: .milliseconds(9))))
        )
        await runtime.ingest(.success(hostID: starlink.id, latency: .milliseconds(22)).withHostMetadata(from: starlink))

        await runtime.deleteHost(starlink.id)
        let stream = await runtime.snapshots()
        var iterator = stream.makeAsyncIterator()
        let nextSnapshot = await iterator.next()
        let snapshot = try XCTUnwrap(nextSnapshot)

        XCTAssertEqual(snapshot.hosts.map(\.id), [gateway.id])
        XCTAssertEqual(snapshot.primaryHost?.id, gateway.id)
        XCTAssertNil(snapshot.healthByHost[starlink.id])
        XCTAssertNil(snapshot.samplesByHost[starlink.id])
        await runtime.stop()
    }

    func testRuntimeResetPreventsFullHistoryBatchFromWritingAfterDiscard() async throws {
        let host = HostConfig(displayName: "Example", address: "example.com")
        let historyStore = DelayedHistoryStore(appendDelay: .milliseconds(80))
        let runtime = PingRuntime(
            hostStore: HostStore(defaultHosts: [host]),
            scheduler: MeasurementScheduler(probeFactory: HangingProbeFactory()),
            historyStore: historyStore
        )

        for index in 0..<32 {
            await runtime.ingest(.success(
                hostID: host.id,
                latency: .milliseconds(Double(index + 1)),
                timestamp: Date(timeIntervalSince1970: Double(index))
            ).withHostMetadata(from: host))
        }

        try await Task.sleep(for: .milliseconds(10))
        await runtime.reset()
        try await Task.sleep(for: .milliseconds(120))

        let samples = await historyStore.samples(hostID: host.id, since: .distantPast, limit: 100)
        XCTAssertTrue(samples.isEmpty)
        await runtime.stop()
    }

    func testOverlappingRuntimeResetsPreservePauseAndShareHistoryDeletion() async throws {
        let historyStore = SuspendedResetHistoryStore()
        let probeFactory = CountingProbeFactory(result: .success(hostID: UUID(), latency: .milliseconds(7)))
        let runtime = PingRuntime(
            scheduler: MeasurementScheduler(probeFactory: probeFactory),
            historyStore: historyStore
        )
        let events = await recordLifecycleEvents(of: runtime)
        let firstFinished = expectation(description: "first reset finishes")
        let secondFinished = expectation(description: "second reset finishes")
        let firstReset = Task {
            await runtime.reset()
            firstFinished.fulfill()
        }
        defer { firstReset.cancel() }
        addTeardownBlock {
            await historyStore.releaseDeletions()
            await runtime.stop()
        }
        try await historyStore.waitUntilDeletionStarts()
        let stopStarted = expectation(description: "measurement stop enters the reset owner")
        let stopFinished = expectation(description: "deferred measurement stop finishes")
        let stopTask = Task {
            await stopRuntime(runtime, started: stopStarted, measurementsOnly: true)
            stopFinished.fulfill()
        }
        defer { stopTask.cancel() }
        await fulfillment(of: [stopStarted], timeout: 1)
        let secondCall = SchedulerCallState()
        let secondReset = Task {
            await runtime.reset()
            await secondCall.recordReturn()
            secondFinished.fulfill()
        }
        defer { secondReset.cancel() }
        guard await waitForLifecycleEvent(.resetCoalesced, in: events) else { return }

        let returnedDuringDeletion = await secondCall.didReturn
        let measurementsDuringDeletion = await probeFactory.createdProbeCount
        XCTAssertFalse(returnedDuringDeletion, "every reset caller must await the shared deletion")
        XCTAssertEqual(measurementsDuringDeletion, 0)

        await historyStore.releaseDeletions()
        await fulfillment(of: [firstFinished, secondFinished, stopFinished], timeout: 1)
        let deletionCount = await historyStore.deletionCount
        let measurementsAfterReset = await probeFactory.createdProbeCount
        XCTAssertEqual(deletionCount, 1, "overlapping reset calls must not launch independent deletions")
        XCTAssertEqual(measurementsAfterReset, 0, "the second reset must not erase the deferred pause")
        await runtime.stop()
    }

    func testOverlappingRuntimeResetsApplyLatestExplicitStartAfterDeletion() async throws {
        try await assertOverlappingResetsApplyLatestStart(measurementsOnly: false)
    }

    func testOverlappingRuntimeResetsApplyLatestExplicitStartAfterMeasurementStop() async throws {
        try await assertOverlappingResetsApplyLatestStart(measurementsOnly: true)
    }

    private func assertOverlappingResetsApplyLatestStart(measurementsOnly: Bool) async throws {
        let historyStore = SuspendedResetHistoryStore()
        let probeFactory = CountingProbeFactory(result: .success(hostID: UUID(), latency: .milliseconds(7)))
        let runtime = PingRuntime(
            scheduler: MeasurementScheduler(probeFactory: probeFactory),
            historyStore: historyStore
        )
        let events = await recordLifecycleEvents(of: runtime)
        let firstFinished = expectation(description: "first reset finishes")
        let secondFinished = expectation(description: "second reset finishes")
        let firstReset = Task {
            await runtime.reset()
            firstFinished.fulfill()
        }
        defer { firstReset.cancel() }
        addTeardownBlock {
            await historyStore.releaseDeletions()
            await runtime.stop()
        }
        try await historyStore.waitUntilDeletionStarts()
        let stopStarted = expectation(description: "stop enters the reset owner")
        let stopFinished = expectation(description: "deferred stop finishes")
        let stopTask = Task {
            await stopRuntime(runtime, started: stopStarted, measurementsOnly: measurementsOnly)
            stopFinished.fulfill()
        }
        defer { stopTask.cancel() }
        await fulfillment(of: [stopStarted], timeout: 1)
        let secondReset = Task {
            await runtime.reset()
            secondFinished.fulfill()
        }
        defer { secondReset.cancel() }
        guard await waitForLifecycleEvent(.resetCoalesced, in: events) else { return }
        await runtime.start()
        let measurementsDuringDeletion = await probeFactory.createdProbeCount
        XCTAssertEqual(measurementsDuringDeletion, 0, "a deferred start must wait for deletion")

        await historyStore.releaseDeletions()
        await fulfillment(of: [firstFinished, secondFinished, stopFinished], timeout: 1)
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while await probeFactory.createdProbeCount == 0, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        let deletionCount = await historyStore.deletionCount
        let measurementsAfterReset = await probeFactory.createdProbeCount
        XCTAssertEqual(deletionCount, 1)
        XCTAssertGreaterThan(measurementsAfterReset, 0, "the latest explicit start must win over the earlier stop")
        await runtime.stop()
    }

    func testRuntimeStopMeasurementsDuringResetJoinsProbeCleanupAndDeletion() async throws {
        let host = HostConfig(displayName: "Example", address: "example.com", interval: .seconds(60))
        let probeStarted = expectation(description: "probe starts before reset")
        let cancellationStarted = expectation(description: "reset cancels the active probe")
        let cleanupGate = ResetProbeCleanupGate()
        let cleanupFinished = SchedulerCallState()
        let historyStore = SuspendedResetHistoryStore()
        let runtime = PingRuntime(
            hostStore: HostStore(defaultHosts: [host]),
            scheduler: MeasurementScheduler(probeFactory: ResetJoinProbeFactory(
                started: probeStarted, cancellationStarted: cancellationStarted,
                cleanupGate: cleanupGate, cleanupFinished: cleanupFinished
            )),
            historyStore: historyStore
        )
        addTeardownBlock {
            await cleanupGate.release()
            await historyStore.releaseDeletions()
            let finished = XCTestExpectation(description: "measurement-stop cleanup finishes")
            let cleanup = Task {
                await runtime.stop()
                finished.fulfill()
            }
            let result = await XCTWaiter.fulfillment(of: [finished], timeout: 1)
            XCTAssertEqual(result, .completed, "released reset gates must permit teardown")
            cleanup.cancel()
        }
        await runtime.start()
        await fulfillment(of: [probeStarted], timeout: 1)
        let resetFinished = expectation(description: "reset owner finishes")
        let resetTask = Task {
            await runtime.reset()
            resetFinished.fulfill()
        }
        defer { resetTask.cancel() }
        await fulfillment(of: [cancellationStarted], timeout: 1)
        let stopStarted = expectation(description: "measurement stop enters the reset owner")
        let stopFinished = expectation(description: "measurement stop joins the reset owner")
        let prematureStop = expectation(description: "measurement stop cannot outlive active cleanup")
        prematureStop.isInverted = true
        let stopCall = SchedulerCallState()
        let stopTask = Task {
            await stopRuntime(runtime, started: stopStarted, measurementsOnly: true)
            let joinedCleanup = await cleanupFinished.didReturn
            if !joinedCleanup { prematureStop.fulfill() }
            XCTAssertTrue(joinedCleanup, "awaiting measurement stop must join the existing probe's cleanup")
            await stopCall.recordReturn()
            stopFinished.fulfill()
        }
        defer { stopTask.cancel() }
        await fulfillment(of: [stopStarted], timeout: 1)
        await fulfillment(of: [prematureStop], timeout: 0.1)

        await cleanupGate.release()
        try await historyStore.waitUntilDeletionStarts()
        let returnedDuringDeletion = await stopCall.didReturn
        XCTAssertFalse(returnedDuringDeletion, "measurement stop must also join the reset's deferred handoff")
        await historyStore.releaseDeletions()
        await fulfillment(of: [resetFinished, stopFinished], timeout: 1)
    }

    func testRuntimeStopDuringResetWaitsForDeletionAndFinalHistoryFlush() async throws {
        let host = HostConfig(displayName: "Example", address: "example.com")
        let historyStore = SuspendedResetHistoryStore(suspendsAppends: true)
        let runtime = PingRuntime(
            hostStore: HostStore(defaultHosts: [host]),
            scheduler: MeasurementScheduler(probeFactory: HangingProbeFactory()),
            historyStore: historyStore
        )
        addTeardownBlock {
            await historyStore.releaseDeletions()
            await historyStore.releaseAppends()
            let finished = XCTestExpectation(description: "runtime cleanup finishes")
            let cleanup = Task {
                await runtime.stop()
                finished.fulfill()
            }
            let result = await XCTWaiter.fulfillment(of: [finished], timeout: 1)
            XCTAssertEqual(result, .completed, "runtime cleanup must not hang after releasing its gates")
            cleanup.cancel()
        }
        let resetFinished = expectation(description: "reset owner finishes")
        let resetTask = Task {
            await runtime.reset()
            resetFinished.fulfill()
        }
        defer { resetTask.cancel() }
        try await historyStore.waitUntilDeletionStarts()
        // Put a real buffered write behind the reset's discard so the final
        // stop must join the write, as well as waiting for deleteAll to return.
        let pending = PingResult.success(hostID: host.id, latency: .milliseconds(12))
        await runtime.ingest(pending)
        let stopStarted = expectation(description: "stop enters the reset owner")
        let stopFinished = expectation(description: "stop finishes after the flush")
        let prematureStop = expectation(description: "stop cannot return before persistence")
        prematureStop.isInverted = true
        let stopCall = SchedulerCallState()
        let stopTask = Task {
            await stopRuntime(runtime, started: stopStarted)
            let saved = await historyStore.samples(hostID: host.id, since: .distantPast, limit: 10)
            if saved != [pending] { prematureStop.fulfill() }
            XCTAssertEqual(saved, [pending], "termination may proceed only after the deferred flush")
            await stopCall.recordReturn()
            stopFinished.fulfill()
        }
        defer { stopTask.cancel() }
        await fulfillment(of: [stopStarted], timeout: 1)
        await fulfillment(of: [prematureStop], timeout: 0.1)

        await historyStore.releaseDeletions()
        try await historyStore.waitUntilAppendStarts()
        let returnedDuringFlush = await stopCall.didReturn
        XCTAssertFalse(returnedDuringFlush, "the deferred stop must join the reset owner's flush")
        await historyStore.releaseAppends()
        await fulfillment(of: [resetFinished, stopFinished], timeout: 1)
        let deletionCount = await historyStore.deletionCount
        XCTAssertEqual(deletionCount, 1)
    }

    func testOverlappingRuntimeResetsRestartWithoutExplicitLifecycleRequest() async throws {
        let historyStore = SuspendedResetHistoryStore()
        let probeFactory = CountingProbeFactory(result: .success(hostID: UUID(), latency: .milliseconds(7)))
        let runtime = PingRuntime(
            scheduler: MeasurementScheduler(probeFactory: probeFactory),
            historyStore: historyStore
        )
        let events = await recordLifecycleEvents(of: runtime)
        let firstFinished = expectation(description: "first reset finishes")
        let secondFinished = expectation(description: "second reset finishes")
        let firstReset = Task {
            await runtime.reset()
            firstFinished.fulfill()
        }
        defer { firstReset.cancel() }
        addTeardownBlock {
            await historyStore.releaseDeletions()
            await runtime.stop()
        }
        try await historyStore.waitUntilDeletionStarts()
        let secondReset = Task {
            await runtime.reset()
            secondFinished.fulfill()
        }
        defer { secondReset.cancel() }
        guard await waitForLifecycleEvent(.resetCoalesced, in: events) else { return }
        let measurementsDuringDeletion = await probeFactory.createdProbeCount
        XCTAssertEqual(measurementsDuringDeletion, 0)

        await historyStore.releaseDeletions()
        await fulfillment(of: [firstFinished, secondFinished], timeout: 1)
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while await probeFactory.createdProbeCount == 0, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        let deletionCount = await historyStore.deletionCount
        let measurementsAfterReset = await probeFactory.createdProbeCount
        XCTAssertEqual(deletionCount, 1)
        XCTAssertGreaterThan(measurementsAfterReset, 0, "a reset without an explicit lifecycle request resumes monitoring")
        await runtime.stop()
    }

    func testResetHistoryObservationTimesOutWithoutDeletionAndCleanupReleasesLateDeletion() async throws {
        let historyStore = SuspendedResetHistoryStore()
        addTeardownBlock { await historyStore.releaseDeletions() }
        let observationFinished = expectation(description: "missing deletion observation times out")
        let observation = Task {
            defer { observationFinished.fulfill() }
            do {
                try await historyStore.waitUntilDeletionStarts(timeout: .milliseconds(20))
                XCTFail("a missing deletion must time out")
            } catch is TestTimeout {
                // Expected: no deletion was started.
            } catch {
                XCTFail("Unexpected observation error: \(error)")
            }
        }
        defer { observation.cancel() }
        await fulfillment(of: [observationFinished], timeout: 1)

        await historyStore.releaseDeletions()
        let deletionFinished = expectation(description: "released deletion finishes")
        let deletion = Task {
            await historyStore.deleteAll()
            deletionFinished.fulfill()
        }
        defer { deletion.cancel() }
        await fulfillment(of: [deletionFinished], timeout: 1)
    }

    func testRuntimeResetDefersLifecycleRequestsUntilDestructivePhaseEnds() async throws {
        let host = HostConfig(displayName: "Example", address: "example.com", interval: .seconds(60))

        // A restart during reset runs only after the destructive phase.
        let restartStore = DeleteGatedHistoryStore()
        let restartProbe = RecordingProbe(results: [
            .success(hostID: host.id, latency: .milliseconds(5))
        ])
        let restartRuntime = PingRuntime(
            hostStore: HostStore(defaultHosts: [host]),
            scheduler: MeasurementScheduler(probeFactory: StaticProbeFactory(probe: restartProbe)),
            historyStore: restartStore
        )
        let restartEvents = await recordLifecycleEvents(of: restartRuntime)
        let resetTask = Task { await restartRuntime.reset() }
        guard await restartStore.waitForDeleteAllStart(timeout: .seconds(1)) else {
            await restartStore.releaseDeleteAll()
            resetTask.cancel()
            await resetTask.value
            return XCTFail("reset did not reach deleteAll during destructive phase")
        }
        let beforeRequest = await restartProbe.measurementCount
        XCTAssertEqual(beforeRequest, 0, "reset must not have started measurements during deleteAll")
        await restartRuntime.restartScheduler(refreshCache: false)
        await waitForLifecycleEvent(.deferredRestart, in: restartEvents)
        let duringDestructivePhase = await restartProbe.measurementCount
        XCTAssertEqual(
            duringDestructivePhase,
            0,
            "a restart requested during reset must wait for the destructive phase to finish"
        )
        await restartStore.releaseDeleteAll()
        await resetTask.value
        var started = false
        for _ in 0..<200 where !started {
            started = await restartProbe.measurementCount >= 1
            if !started { try await Task.sleep(for: .milliseconds(5)) }
        }
        XCTAssertTrue(started, "reset's final step must apply the deferred restart")
        await restartRuntime.stop()

        // A pause (stopMeasurements) during reset is replayed as a pause,
        // not escalated to stop(): the snapshot stream must stay live.
        let pauseStore = DeleteGatedHistoryStore()
        let pauseRuntime = PingRuntime(
            hostStore: HostStore(defaultHosts: [host]),
            scheduler: MeasurementScheduler(probeFactory: HangingProbeFactory()),
            historyStore: pauseStore
        )
        let pauseObserver = RuntimeStreamFinishObserver()
        let pauseStream = await pauseRuntime.snapshots()
        await pauseObserver.observeSnapshots(pauseStream)
        let pauseEvents = await recordLifecycleEvents(of: pauseRuntime)
        let pauseReset = Task { await pauseRuntime.reset() }
        guard await pauseStore.waitForDeleteAllStart(timeout: .seconds(1)) else {
            await pauseStore.releaseDeleteAll()
            pauseReset.cancel()
            await pauseReset.value
            return XCTFail("pause reset did not reach deleteAll during destructive phase")
        }
        let pauseRequest = Task { await pauseRuntime.stopMeasurements() }
        await waitForLifecycleEvent(.deferredPause, in: pauseEvents)
        await pauseStore.releaseDeleteAll()
        await pauseReset.value
        await pauseRequest.value
        var pauseSentinel = host
        pauseSentinel.displayName = "Pause Stream Sentinel"
        await pauseRuntime.upsertHost(pauseSentinel)
        let sawPauseSentinel = await pauseObserver.waitForHostName(
            pauseSentinel.displayName,
            timeout: .seconds(1)
        )
        XCTAssertTrue(
            sawPauseSentinel,
            "stopMeasurements during reset must leave the snapshot stream able to deliver new snapshots"
        )
        let pauseFinished = await pauseObserver.isFinished()
        XCTAssertFalse(
            pauseFinished,
            "stopMeasurements during reset must not finish the snapshot/alert streams like a full stop"
        )
        await pauseRuntime.stop()
        let pauseFinishedAfterStop = await pauseObserver.waitUntilFinished(timeout: .seconds(1))
        XCTAssertTrue(pauseFinishedAfterStop)

        // A full stop during reset waits for the destructive phase and is
        // applied before stop() returns.
        let stopStore = DeleteGatedHistoryStore()
        let stopRuntime = PingRuntime(
            hostStore: HostStore(defaultHosts: [host]),
            scheduler: MeasurementScheduler(probeFactory: HangingProbeFactory()),
            historyStore: stopStore
        )
        let stopObserver = RuntimeStreamFinishObserver()
        let stopStream = await stopRuntime.snapshots()
        await stopObserver.observeSnapshots(stopStream)
        let stopEvents = await recordLifecycleEvents(of: stopRuntime)
        let stopReset = Task { await stopRuntime.reset() }
        guard await stopStore.waitForDeleteAllStart(timeout: .seconds(1)) else {
            await stopStore.releaseDeleteAll()
            stopReset.cancel()
            await stopReset.value
            return XCTFail("stop reset did not reach deleteAll during destructive phase")
        }
        let stopDone = CompletionFlag()
        let stopRequest = Task {
            await stopRuntime.stop()
            stopEvents.recordToken("stopReturned")
            await stopDone.set()
        }
        await waitForLifecycleEvent(.deferredStop, in: stopEvents)
        let stopCompletedEarly = await stopDone.isSet()
        XCTAssertFalse(stopCompletedEarly, "deferred stop must wait for the in-flight reset")
        await stopStore.releaseDeleteAll()
        await stopReset.value
        await stopRequest.value
        let stopTrace = stopEvents.traceSnapshot()
        let finishIndex = try XCTUnwrap(stopTrace.firstIndex(of: "event:snapshotStreamFinished"))
        let returnIndex = try XCTUnwrap(stopTrace.firstIndex(of: "stopReturned"))
        XCTAssertLessThan(
            finishIndex,
            returnIndex,
            "deferred stop must not return before producer-side stream teardown: \(stopTrace)"
        )
        let stopFinished = await stopObserver.waitUntilFinished(timeout: .seconds(1))
        XCTAssertTrue(stopFinished, "reset must apply a full stop requested during its destructive phase")
    }

    func testOverlappingResetsCoalesceAndKeepPauseDeferredUntilDeletionCompletes() async throws {
        let host = HostConfig(displayName: "Example", address: "example.com", interval: .seconds(60))
        let historyStore = QueueGatedHistoryStore()
        let probe = RecordingProbe(results: [
            .success(hostID: host.id, latency: .milliseconds(5))
        ])
        let runtime = PingRuntime(
            hostStore: HostStore(defaultHosts: [host]),
            scheduler: MeasurementScheduler(probeFactory: StaticProbeFactory(probe: probe)),
            historyStore: historyStore
        )
        let observer = RuntimeStreamFinishObserver()
        let stream = await runtime.snapshots()
        await observer.observeSnapshots(stream)
        let events = await recordLifecycleEvents(of: runtime)

        let firstReset = Task { await runtime.reset() }
        var deleteCalls = await historyStore.deleteAllCount()
        var attempts = 0
        while deleteCalls < 1, attempts < 200 {
            try await Task.sleep(for: .milliseconds(5))
            deleteCalls = await historyStore.deleteAllCount()
            attempts += 1
        }
        XCTAssertEqual(deleteCalls, 1)
        let pauseRequest = Task { await runtime.stopMeasurements() }
        let secondReset = Task { await runtime.reset() }
        await waitForLifecycleEvent(.deferredPause, in: events)
        await waitForLifecycleEvent(.resetCoalesced, in: events)
        let coalescedDeleteCalls = await historyStore.deleteAllCount()
        XCTAssertEqual(coalescedDeleteCalls, 1, "overlapping reset must coalesce into the in-flight operation")
        let measurementsWhileBlocked = await probe.measurementCount
        XCTAssertEqual(measurementsWhileBlocked, 0)
        let finishedWhileBlocked = await observer.isFinished()
        XCTAssertFalse(finishedWhileBlocked)

        await historyStore.releaseAll()
        await firstReset.value
        await secondReset.value
        await pauseRequest.value
        let finalDeleteCalls = await historyStore.deleteAllCount()
        XCTAssertEqual(finalDeleteCalls, 1, "overlapping reset must not run a second deletion after release")
        let measurementsAfter = await probe.measurementCount
        XCTAssertEqual(measurementsAfter, 0, "the deferred pause must survive coalesced resets")
        var resetSentinel = host
        resetSentinel.displayName = "Reset Stream Sentinel"
        await runtime.upsertHost(resetSentinel)
        let sawResetSentinel = await observer.waitForHostName(
            resetSentinel.displayName,
            timeout: .seconds(1)
        )
        XCTAssertTrue(sawResetSentinel, "a measurement pause must leave streams able to deliver snapshots")
        let finishedAfter = await observer.isFinished()
        XCTAssertFalse(finishedAfter, "a measurement pause keeps streams live")
        await runtime.stop()
    }

    func testDeferredFullStopSurvivesFollowingPauseDuringReset() async throws {
        let host = HostConfig(displayName: "Example", address: "example.com", interval: .seconds(60))
        let historyStore = QueueGatedHistoryStore()
        let runtime = PingRuntime(
            hostStore: HostStore(defaultHosts: [host]),
            scheduler: MeasurementScheduler(probeFactory: HangingProbeFactory()),
            historyStore: historyStore
        )
        let observer = RuntimeStreamFinishObserver()
        let stream = await runtime.snapshots()
        await observer.observeSnapshots(stream)
        let events = await recordLifecycleEvents(of: runtime)

        let resetTask = Task { await runtime.reset() }
        var deleteCalls = await historyStore.deleteAllCount()
        var attempts = 0
        while deleteCalls < 1, attempts < 200 {
            try await Task.sleep(for: .milliseconds(5))
            deleteCalls = await historyStore.deleteAllCount()
            attempts += 1
        }
        XCTAssertEqual(deleteCalls, 1)
        let stopDone = CompletionFlag()
        let stopTask = Task {
            await runtime.stop()
            events.recordToken("stopReturned")
            await stopDone.set()
        }
        await waitForLifecycleEvent(.deferredStop, in: events)
        let stoppedEarly = await stopDone.isSet()
        XCTAssertFalse(stoppedEarly, "deferred full stop must wait for reset completion")
        let pauseTask = Task { await runtime.stopMeasurements() }
        await waitForLifecycleEvent(.deferredPause, in: events)

        await historyStore.releaseAll()
        await resetTask.value
        await stopTask.value
        await pauseTask.value
        let stopTrace = events.traceSnapshot()
        let finishIndex = try XCTUnwrap(stopTrace.firstIndex(of: "event:snapshotStreamFinished"))
        let returnIndex = try XCTUnwrap(stopTrace.firstIndex(of: "stopReturned"))
        XCTAssertLessThan(
            finishIndex,
            returnIndex,
            "deferred stop must complete producer-side stream teardown before returning: \(stopTrace)"
        )
        let finished = await observer.waitUntilFinished(timeout: .seconds(1))
        XCTAssertTrue(finished, "a pause following a deferred full stop must not weaken it")
    }

    func testRuntimeRestartRacingStopFlushKeepsSnapshotStreamLive() async throws {
        let host = HostConfig(displayName: "Example", address: "example.com", interval: .seconds(60))
        let historyStore = ControlledHistoryStore()
        let runtime = PingRuntime(
            hostStore: HostStore(defaultHosts: [host]),
            scheduler: MeasurementScheduler(probeFactory: HangingProbeFactory()),
            historyStore: historyStore
        )
        let observer = RuntimeStreamFinishObserver()
        let stream = await runtime.snapshots()
        await observer.observeSnapshots(stream)
        let events = await recordLifecycleEvents(of: runtime)

        await runtime.ingest(
            .success(hostID: host.id, latency: .milliseconds(8)).withHostMetadata(from: host)
        )
        guard await historyStore.waitForAppendCount(1, timeout: .seconds(1)) else {
            await historyStore.releaseAppends()
            await runtime.stop()
            return XCTFail("runtime did not start flushing pending history before deadline")
        }

        let stopTask = Task { await runtime.stop() }
        await waitForLifecycleEvent(.stopFlushStarted, in: events)
        let restartTask = Task {
            await runtime.restartScheduler(refreshCache: false)
        }
        await restartTask.value
        await historyStore.releaseAppends()
        await stopTask.value

        // Positive liveness check: a unique sentinel snapshot must arrive
        // over the live stream (a finished stream never receives it).
        var sentinel = host
        sentinel.displayName = "Restart Stream Sentinel"
        await runtime.upsertHost(sentinel)
        let delivered = await observer.waitForHostName(sentinel.displayName, timeout: .seconds(1))
        XCTAssertTrue(
            delivered,
            "a stop superseded during its history flush must leave the snapshot stream live"
        )
        let finished = await observer.isFinished()
        XCTAssertFalse(
            finished,
            "a stop superseded during its history flush must not finish the restart's stream"
        )
        await runtime.stop()
        let finishedAfterStop = await observer.waitUntilFinished(timeout: .seconds(1))
        XCTAssertTrue(finishedAfterStop)
    }

    func testResetPreventsEarlierStoppedFlushFromClosingStreams() async throws {
        let host = HostConfig(displayName: "Example", address: "example.com", interval: .seconds(60))
        let historyStore = ControlledHistoryStore()
        let runtime = PingRuntime(
            hostStore: HostStore(defaultHosts: [host]),
            scheduler: MeasurementScheduler(probeFactory: HangingProbeFactory()),
            historyStore: historyStore
        )
        let observer = RuntimeStreamFinishObserver()
        let stream = await runtime.snapshots()
        await observer.observeSnapshots(stream)
        let events = await recordLifecycleEvents(of: runtime)

        await runtime.ingest(
            .success(hostID: host.id, latency: .milliseconds(8)).withHostMetadata(from: host)
        )
        guard await historyStore.waitForAppendCount(1, timeout: .seconds(1)) else {
            await historyStore.releaseAppends()
            await runtime.stop()
            return XCTFail("runtime did not start flushing pending history before deadline")
        }

        let stopTask = Task { await runtime.stop() }
        await waitForLifecycleEvent(.stopFlushStarted, in: events)
        let flushOwnsAppend = await historyStore.waitForAppendCancellation(timeout: .seconds(1))
        XCTAssertTrue(flushOwnsAppend, "stop's manual flush must own the blocked append before reset")
        let resetTask = Task { await runtime.reset() }
        await waitForLifecycleEvent(.resetStarted, in: events)
        // Release the gated write before awaiting reset: reset's discard step
        // may join the blocked flush task.
        await historyStore.releaseAppends()
        await resetTask.value
        await stopTask.value
        let persisted = await historyStore.samples(hostID: host.id, since: .distantPast, limit: 10)
        XCTAssertTrue(persisted.isEmpty, "the prior flush must finish before reset deletes history")

        var sentinel = host
        sentinel.displayName = "Reset Stream Sentinel"
        await runtime.upsertHost(sentinel)
        let delivered = await observer.waitForHostName(sentinel.displayName, timeout: .seconds(1))
        XCTAssertTrue(
            delivered,
            "reset must keep streams live even when an earlier stop was flushing history"
        )
        let finished = await observer.isFinished()
        XCTAssertFalse(finished, "earlier stop must not close streams after reset resumes monitoring")
        await runtime.stop()
        let finishedAfterStop = await observer.waitUntilFinished(timeout: .seconds(1))
        XCTAssertTrue(finishedAfterStop)
    }

    func testRuntimeStopTeardownSurvivesConcurrentMeasurementPause() async throws {
        let host = HostConfig(displayName: "Example", address: "example.com", interval: .seconds(60))
        let historyStore = ControlledHistoryStore()
        let runtime = PingRuntime(
            hostStore: HostStore(defaultHosts: [host]),
            scheduler: MeasurementScheduler(probeFactory: HangingProbeFactory()),
            historyStore: historyStore
        )
        let observer = RuntimeStreamFinishObserver()
        let stream = await runtime.snapshots()
        await observer.observeSnapshots(stream)
        let events = await recordLifecycleEvents(of: runtime)

        await runtime.ingest(
            .success(hostID: host.id, latency: .milliseconds(8)).withHostMetadata(from: host)
        )
        guard await historyStore.waitForAppendCount(1, timeout: .seconds(1)) else {
            await historyStore.releaseAppends()
            await runtime.stop()
            return XCTFail("runtime did not start flushing pending history before deadline")
        }

        let stopTask = Task { await runtime.stop() }
        await waitForLifecycleEvent(.stopFlushStarted, in: events)
        // A system-sleep pause landing while stop() is flushing history must
        // not cancel the explicit stop's stream teardown.
        await runtime.stopMeasurements()
        await historyStore.releaseAppends()
        await stopTask.value

        let finished = await observer.waitUntilFinished(timeout: .seconds(1))
        XCTAssertTrue(finished, "stop() must still finish snapshot/alert streams after a concurrent pause")
    }

    func testRuntimeStopSupersededDuringSchedulerShutdownStillFlushesPendingHistory() async throws {
        let host = HostConfig(displayName: "Example", address: "example.com", interval: .seconds(60))
        let historyStore = ControlledHistoryStore()
        let joinTracker = StrictSchedulerJoinTracker(oldHostID: host.id)
        let runtime = PingRuntime(
            hostStore: HostStore(defaultHosts: [host]),
            scheduler: MeasurementScheduler(probeFactory: StrictSchedulerJoinProbeFactory(tracker: joinTracker)),
            historyStore: historyStore
        )
        let events = await recordLifecycleEvents(of: runtime)
        await runtime.start()
        guard await joinTracker.waitUntilOldProbeStarts(timeout: .seconds(1)) else {
            await joinTracker.releaseOldCleanup()
            await runtime.stop()
            return XCTFail("scheduler probe did not start before deadline")
        }

        await runtime.ingest(
            .success(hostID: host.id, latency: .milliseconds(8)).withHostMetadata(from: host)
        )
        guard await historyStore.waitForAppendCount(1, timeout: .seconds(1)) else {
            await joinTracker.releaseOldCleanup()
            await historyStore.releaseAppends()
            await runtime.stop()
            return XCTFail("runtime did not start flushing pending history before deadline")
        }

        let firstStopDone = CompletionFlag()
        let secondStopDone = CompletionFlag()
        let firstStop = Task {
            await runtime.stop()
            await firstStopDone.set()
        }
        guard await waitForLifecycleEvent(.fullStopClaimed, in: events) else {
            await joinTracker.releaseOldCleanup()
            await historyStore.releaseAppends()
            await firstStop.value
            await runtime.stop()
            return XCTFail("first stop did not claim the full-stop token before deadline")
        }
        guard await joinTracker.waitUntilOldCancellationStarts(timeout: .seconds(1)) else {
            await joinTracker.releaseOldCleanup()
            await historyStore.releaseAppends()
            await firstStop.value
            await runtime.stop()
            return XCTFail("scheduler cancellation did not start before deadline")
        }
        let secondStop = Task {
            await runtime.stop()
            await secondStopDone.set()
        }
        // The second stop owns the full-stop token before we release the
        // blocked scheduler cleanup, so the first stop is deterministically
        // superseded when it resumes.
        guard await waitForLifecycleEvent(.fullStopClaimed, in: events) else {
            await joinTracker.releaseOldCleanup()
            await historyStore.releaseAppends()
            await firstStop.value
            await secondStop.value
            await runtime.stop()
            return XCTFail("second stop did not claim the full-stop token before deadline")
        }

        await joinTracker.releaseOldCleanup()
        guard await waitForLifecycleEvent(.stopSupersededFlushStarted, in: events),
              await waitForLifecycleEvent(.stopSupersededFlushWaiting, in: events) else {
            await historyStore.releaseAppends()
            await firstStop.value
            await secondStop.value
            await runtime.stop()
            return XCTFail("superseded stop did not enter its history flush before deadline")
        }
        let flushCancelledBlockedAppend = await historyStore.waitForAppendCancellation(timeout: .seconds(1))
        XCTAssertTrue(
            flushCancelledBlockedAppend,
            "superseded stop must enter flushNow and wait on the blocked append"
        )
        let firstFinishedWhileHistoryBlocked = await firstStopDone.isSet()
        XCTAssertFalse(
            firstFinishedWhileHistoryBlocked,
            "a superseded stop must not return while pending history is unflushed"
        )
        let secondFinishedWhileHistoryBlocked = await secondStopDone.isSet()
        XCTAssertFalse(
            secondFinishedWhileHistoryBlocked,
            "the owning stop must also wait for the in-flight history write before returning"
        )

        await historyStore.releaseAppends()
        await firstStop.value
        await secondStop.value
        let samples = await historyStore.samples(hostID: host.id, since: .distantPast, limit: 10)
        XCTAssertEqual(samples.count, 1)
    }

    func testRuntimeStopFlushesPendingHistoryFromCancelledTask() async throws {
        let host = HostConfig(displayName: "Example", address: "example.com")
        let historyStore = DelayedHistoryStore(appendDelay: .milliseconds(1))
        let runtime = PingRuntime(
            hostStore: HostStore(defaultHosts: [host]),
            scheduler: MeasurementScheduler(probeFactory: CountingProbeFactory(result: .success(hostID: host.id, latency: .milliseconds(7)))),
            historyStore: historyStore
        )
        await runtime.ingest(.success(hostID: host.id, latency: .milliseconds(12)).withHostMetadata(from: host))

        let stopTask = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            await runtime.stop()
        }
        await stopTask.value

        let samples = await historyStore.samples(hostID: host.id, since: .distantPast, limit: 10)
        XCTAssertEqual(samples.count, 1)
    }

    func testRuntimeDiscardPendingLeavesNoLiveFlushTask() async throws {
        let host = HostConfig(displayName: "Example", address: "example.com")
        let historyStore = ControlledHistoryStore()
        let runtime = PingRuntime(
            hostStore: HostStore(defaultHosts: [host]),
            scheduler: MeasurementScheduler(probeFactory: HangingProbeFactory()),
            historyStore: historyStore
        )

        for index in 0..<32 {
            await runtime.ingest(.success(
                hostID: host.id,
                latency: .milliseconds(Double(index + 1)),
                timestamp: Date(timeIntervalSince1970: Double(index))
            ).withHostMetadata(from: host))
        }
        guard await historyStore.waitForAppendCount(1, timeout: .seconds(1)) else {
            await historyStore.releaseAppends()
            await runtime.stop()
            return XCTFail("runtime did not start flushing pending history before deadline")
        }

        let resetTask = Task {
            await runtime.reset()
        }
        try await Task.sleep(for: .milliseconds(50))
        for index in 32..<64 {
            await runtime.ingest(.success(
                hostID: host.id,
                latency: .milliseconds(Double(index + 1)),
                timestamp: Date(timeIntervalSince1970: Double(index))
            ).withHostMetadata(from: host))
        }

        await historyStore.releaseAppends()
        await resetTask.value
        let appendCountAfterReset = await historyStore.appendCount
        try await Task.sleep(for: .milliseconds(350))
        let finalAppendCount = await historyStore.appendCount
        let finalSamples = await historyStore.samples(hostID: host.id, since: .distantPast, limit: 100)

        XCTAssertEqual(finalAppendCount, appendCountAfterReset)
        XCTAssertTrue(finalSamples.isEmpty)
        await runtime.stop()
    }

    func testRuntimeRemovesStaleStarlinkBeforeSnapshotObservation() async throws {
        let gateway = HostConfig(displayName: "Default Gateway", address: "192.168.101.1", method: .tcp, port: 80)
        let starlink = HostConfig.defaultStarlinkDish
        let runtime = PingRuntime(
            hostStore: HostStore(defaultHosts: [gateway, starlink], primaryHostID: starlink.id),
            scheduler: MeasurementScheduler(probeFactory: CountingProbeFactory(result: .success(hostID: gateway.id, latency: .milliseconds(9))))
        )
        await runtime.ingest(.success(hostID: starlink.id, latency: .milliseconds(22)).withHostMetadata(from: starlink))

        let removedIDs = await runtime.removeStarlinkHosts()
        let stream = await runtime.snapshots()
        var iterator = stream.makeAsyncIterator()
        let nextSnapshot = await iterator.next()
        let snapshot = try XCTUnwrap(nextSnapshot)

        XCTAssertEqual(removedIDs, [starlink.id])
        XCTAssertEqual(snapshot.hosts.map(\.id), [gateway.id])
        XCTAssertEqual(snapshot.primaryHost?.id, gateway.id)
        XCTAssertNil(snapshot.healthByHost[starlink.id])
        XCTAssertNil(snapshot.samplesByHost[starlink.id])
        await runtime.stop()
    }

    func testDisplayPresenterFiltersSamplesToSelectedRange() {
        let hostID = UUID()
        let now = Date(timeIntervalSince1970: 10_000)
        var series = SampleSeries(hostID: hostID, capacity: 10)
        series.append(.success(hostID: hostID, latency: .milliseconds(10), timestamp: now.addingTimeInterval(-400)))
        series.append(.success(hostID: hostID, latency: .milliseconds(20), timestamp: now.addingTimeInterval(-299)))
        series.append(.failure(hostID: hostID, reason: .timeout, timestamp: now))

        let visible = DisplayStatePresenter().visibleSamples(in: series, range: .fiveMinutes, now: now)

        XCTAssertEqual(visible.map(\.timestamp), [now.addingTimeInterval(-299), now])
    }

    func testDisplayPresenterMergesHistoryAndLiveSamplesWithoutDuplicates() {
        let hostID = UUID()
        let duplicateID = UUID()
        let now = Date(timeIntervalSince1970: 20_000)
        let old = PingResult.success(hostID: hostID, latency: .milliseconds(1), timestamp: now.addingTimeInterval(-400))
        let duplicateFromHistory = PingResult(id: duplicateID, hostID: hostID, timestamp: now.addingTimeInterval(-20), latency: .milliseconds(10), failureReason: nil)
        let duplicateFromLive = PingResult(id: duplicateID, hostID: hostID, timestamp: now.addingTimeInterval(-20), latency: .milliseconds(11), failureReason: nil)
        let newest = PingResult.failure(hostID: hostID, reason: .timeout, timestamp: now)

        let merged = DisplayStatePresenter().mergedSamples(
            history: [old, duplicateFromHistory],
            live: [duplicateFromLive, newest],
            range: .fiveMinutes,
            now: now
        )

        XCTAssertEqual(merged.map(\.id), [duplicateID, newest.id])
        XCTAssertEqual(merged.first?.latency?.milliseconds, 11)
    }

    func testMenuDisplayStateFormatsStableStatus() {
        let host = HostConfig(displayName: "Cloudflare DNS", address: "1.1.1.1")
        var health = HostHealth(hostID: host.id, thresholds: host.thresholds)
        let presenter = DisplayStatePresenter()

        XCTAssertEqual(presenter.menuBarState(for: host, health: health).text, "--ms")
        XCTAssertEqual(presenter.menuBarState(for: host, health: health).color, .gray)

        health.ingest(.success(hostID: host.id, latency: .milliseconds(14.6)))

        XCTAssertEqual(presenter.menuBarState(for: host, health: health).text, "15ms")
        XCTAssertEqual(presenter.menuBarState(for: host, health: health).color, .green)
    }

    func testRangeStatusAgesOutStaleLatestResult() {
        let now = Date(timeIntervalSince1970: 30_000)
        let host = HostConfig(displayName: "Default Gateway", address: "192.168.101.1")
        var health = HostHealth(hostID: host.id, thresholds: host.thresholds)
        health.ingest(.success(hostID: host.id, latency: .milliseconds(6), timestamp: now.addingTimeInterval(-90)))

        let presenter = DisplayStatePresenter()
        let state = presenter.rangeStatusState(for: host, health: health, range: .oneMinute, now: now)

        XCTAssertEqual(state.text, "--ms")
        XCTAssertEqual(state.color, .gray)
        XCTAssertEqual(presenter.rangeStatusLabel(for: health, range: .oneMinute, now: now), "No Recent Data")
    }

    func testRangeStatusUsesRecentLatestResult() {
        let now = Date(timeIntervalSince1970: 30_000)
        let host = HostConfig(displayName: "Default Gateway", address: "192.168.101.1")
        var health = HostHealth(hostID: host.id, thresholds: host.thresholds)
        health.ingest(.success(hostID: host.id, latency: .milliseconds(6), timestamp: now.addingTimeInterval(-20)))

        let presenter = DisplayStatePresenter()
        let state = presenter.rangeStatusState(for: host, health: health, range: .oneMinute, now: now)

        XCTAssertEqual(state.text, "6ms")
        XCTAssertEqual(state.color, .green)
        XCTAssertEqual(presenter.rangeStatusLabel(for: health, range: .oneMinute, now: now), "Healthy")
    }

    func testLatencyGraphScaleUsesReadableMaximumFromVisibleSamples() {
        let scale = LatencyGraphScale(latencies: [14, 78, 107])

        XCTAssertEqual(scale.maximumMilliseconds, 107)
        XCTAssertEqual(scale.axisMaximumMilliseconds, 125)
        XCTAssertEqual(scale.tickMilliseconds, [125, 62.5, 0])
        XCTAssertEqual(scale.label(for: scale.axisMaximumMilliseconds), "125ms")
    }

    func testMenuBarGlyphContentStacksDotOverLatency() {
        let host = HostConfig(displayName: "Cloudflare DNS", address: "1.1.1.1")
        var health = HostHealth(hostID: host.id, thresholds: host.thresholds)
        health.ingest(.success(hostID: host.id, latency: .milliseconds(22)))

        let content = DisplayStatePresenter().menuBarGlyphContent(for: host, health: health)

        XCTAssertEqual(content.latencyText, "22ms")
        XCTAssertEqual(content.dotDiameter, 8)
        XCTAssertEqual(content.itemWidth, 34)
        XCTAssertEqual(content.fontSize, 9.5)
        XCTAssertEqual(content.fontWeight, .regular)
        XCTAssertEqual(content.textBaselineY, 0)
        XCTAssertEqual(content.color, .green)
        XCTAssertTrue(content.accessibilityLabel.contains("22ms"))
    }

    func testHostStatusSummariesIncludeEndpointLatencyAndStatus() {
        let gateway = HostConfig(
            displayName: "Default Gateway",
            address: "192.168.42.1",
            tier: .localGateway,
            method: .tcp,
            port: 80
        )
        var health = HostHealth(hostID: gateway.id, thresholds: gateway.thresholds)
        health.ingest(.success(hostID: gateway.id, latency: .milliseconds(5.4)).withHostMetadata(from: gateway))
        let snapshot = RuntimeSnapshot(
            hosts: [gateway],
            primaryHostID: gateway.id,
            healthByHost: [gateway.id: health],
            samplesByHost: [:]
        )

        let summaries = DisplayStatePresenter().hostStatusSummaries(in: snapshot)

        XCTAssertEqual(summaries.map(\.name), ["Default Gateway"])
        XCTAssertEqual(summaries.map(\.endpoint), ["TCP 192.168.42.1:80"])
        XCTAssertEqual(summaries.map(\.statusText), ["Healthy"])
        XCTAssertEqual(summaries.map(\.latencyText), ["5ms"])
        XCTAssertEqual(summaries.map(\.color), [.green])
        XCTAssertTrue(summaries.first?.accessibilityLabel.contains("Default Gateway TCP 192.168.42.1:80 Healthy 5ms") == true)
    }

    func testHostStatusSummariesKeepHostsWithoutMeasurementsVisible() {
        let gateway = HostConfig(displayName: "Default Gateway", address: "192.168.42.1", tier: .localGateway, method: .tcp, port: 80)
        let internet = HostConfig(displayName: "Cloudflare DNS", address: "1.1.1.1", tier: .upstream, method: .https, port: 443)
        let snapshot = RuntimeSnapshot(
            hosts: [gateway, internet],
            primaryHostID: gateway.id,
            healthByHost: [:],
            samplesByHost: [:]
        )

        let summaries = DisplayStatePresenter().hostStatusSummaries(in: snapshot)

        XCTAssertEqual(summaries.map(\.name), ["Default Gateway", "Cloudflare DNS"])
        XCTAssertEqual(summaries.map(\.statusText), ["No Data", "No Data"])
        XCTAssertEqual(summaries.map(\.latencyText), ["--", "--"])
        XCTAssertEqual(summaries.map(\.color), [.gray, .gray])
    }

    func testRuntimeStaleIngestDoesNotRegressHealthOrAlerts() async throws {
        let host = HostConfig(
            displayName: "Example",
            address: "example.com",
            thresholds: LatencyThresholds(degradedMilliseconds: 100, downAfterFailures: 1)
        )
        let runtime = PingRuntime(
            hostStore: HostStore(defaultHosts: [host]),
            scheduler: MeasurementScheduler(probeFactory: HangingProbeFactory())
        )
        let alertStream = await runtime.alerts()
        let base = Date(timeIntervalSince1970: 21_000)

        await runtime.ingest(.success(hostID: host.id, latency: .milliseconds(5), timestamp: base.addingTimeInterval(10)))
        // Buffered-from-previous-generation failures arriving AFTER the newer
        // success: even beyond the old three-strike count they must not
        // regress health, replace the live anchor, or emit any alert.
        for offset in 0..<4 {
            await runtime.ingest(.failure(
                hostID: host.id,
                reason: .timeout,
                timestamp: base.addingTimeInterval(Double(offset))
            ))
        }
        let snapshot = await runtime.currentSnapshot()
        XCTAssertEqual(snapshot.healthByHost[host.id]?.status, .healthy)
        await runtime.stop()

        let decisions = await collectDecisions(from: alertStream)
        XCTAssertTrue(decisions.isEmpty, "stale failure must not alert: \(decisions)")
    }

    func testDirectRuntimeIngestReanchorsAfterBackwardClockCorrection() async throws {
        let host = HostConfig(
            displayName: "Example",
            address: "example.com",
            thresholds: LatencyThresholds(degradedMilliseconds: 100, downAfterFailures: 1)
        )
        let runtime = PingRuntime(
            hostStore: HostStore(defaultHosts: [host]),
            scheduler: MeasurementScheduler(probeFactory: HangingProbeFactory())
        )
        let alertStream = await runtime.alerts()

        // Anchor recorded while the wall clock was 10 minutes fast.
        await runtime.ingest(.success(
            hostID: host.id,
            latency: .milliseconds(5),
            timestamp: Date().addingTimeInterval(600)
        ))
        // The clock is corrected backwards; the next current probe result is
        // older than the stale anchor but must still count immediately (not
        // be dropped for the first downAfterFailures probes).
        await runtime.ingest(.failure(hostID: host.id, reason: .timeout, timestamp: Date()))
        let snapshot = await runtime.currentSnapshot()
        XCTAssertEqual(snapshot.healthByHost[host.id]?.status, .down)
        await runtime.stop()

        let decisions = await collectDecisions(from: alertStream)
        XCTAssertFalse(
            decisions.isEmpty,
            "current failure after a backward clock step must alert: \(decisions)"
        )
    }

    func testRuntimeAcceptsCurrentResultsAfterBackwardClockCorrection() async throws {
        let host = HostConfig(
            displayName: "Example",
            address: "example.com",
            interval: .seconds(5),
            thresholds: LatencyThresholds(degradedMilliseconds: 100, downAfterFailures: 1)
        )
        // Anchor recorded while the wall clock was 10 minutes fast, followed
        // by the next current probe after the clock is corrected backwards.
        let results: [PingResult] = [
            .success(hostID: host.id, latency: .milliseconds(5), timestamp: Date().addingTimeInterval(600)),
            .failure(hostID: host.id, reason: .timeout, timestamp: Date())
        ]
        let probe = RecordingProbe(results: results)
        let clock = ManualClock()
        let runtime = PingRuntime(
            hostStore: HostStore(defaultHosts: [host]),
            scheduler: MeasurementScheduler(probeFactory: StaticProbeFactory(probe: probe), clock: clock),
            historyStore: DelayedHistoryStore(appendDelay: .zero)
        )
        addTeardownBlock { await runtime.stop() }
        let alertStream = await runtime.alerts()
        await runtime.start()
        try await clock.waitForSleepers(atLeast: 1)
        clock.advance(by: .seconds(5))
        try await clock.waitForSleepers(atLeast: 1)
        // The clock is corrected backwards; the next current probe result is
        // older than the stale anchor but must still count immediately (not
        // be dropped for the first downAfterFailures probes).
        let stored = try await waitForHistorySamples(in: runtime, hostID: host.id, count: 2)
        let snapshot = await runtime.currentSnapshot()
        XCTAssertEqual(stored.count, 2)
        XCTAssertEqual(snapshot.healthByHost[host.id]?.status, .down)
        XCTAssertEqual(snapshot.healthByHost[host.id]?.latestResult?.id, results[1].id)
        await runtime.stop()

        let decisions = await collectDecisions(from: alertStream)
        XCTAssertFalse(
            decisions.isEmpty,
            "current failure after a backward clock step must alert: \(decisions)"
        )
    }

    func testRuntimeAcceptsBufferedSchedulerFailuresAfterShortBackwardClockCorrection() async throws {
        let host = HostConfig(
            displayName: "Example",
            address: "example.com",
            interval: .seconds(5),
            thresholds: LatencyThresholds(degradedMilliseconds: 100, downAfterFailures: 2)
        )
        // All timestamps precede ingestion, as when a delayed consumer drains
        // results after the clock has caught up with its pre-correction anchor.
        let base = Date(timeIntervalSince1970: 21_000)
        let results: [PingResult] = [
            .success(hostID: host.id, latency: .milliseconds(5), timestamp: base.addingTimeInterval(10)),
            .failure(hostID: host.id, reason: .timeout, timestamp: base.addingTimeInterval(1)),
            .failure(hostID: host.id, reason: .timeout, timestamp: base.addingTimeInterval(5))
        ]
        let probe = RecordingProbe(results: results)
        let clock = ManualClock()
        let runtime = PingRuntime(
            hostStore: HostStore(defaultHosts: [host]),
            scheduler: MeasurementScheduler(probeFactory: StaticProbeFactory(probe: probe), clock: clock),
            historyStore: DelayedHistoryStore(appendDelay: .zero),
            notificationRules: NotificationRuleSet(cooldown: .seconds(0), alertTypes: [.hostDown])
        )
        addTeardownBlock { await runtime.stop() }
        let alertStream = await runtime.alerts()
        await runtime.start()
        try await clock.waitForSleepers(atLeast: 1)
        clock.advance(by: .seconds(5))
        try await clock.waitForSleepers(atLeast: 1)
        clock.advance(by: .seconds(5))
        try await clock.waitForSleepers(atLeast: 1)

        let stored = try await waitForHistorySamples(in: runtime, hostID: host.id, count: 3)
        let snapshot = await runtime.currentSnapshot()
        XCTAssertEqual(stored.count, 3, "all three measured results must reach ingestion")
        XCTAssertEqual(snapshot.healthByHost[host.id]?.status, .down)
        XCTAssertEqual(snapshot.healthByHost[host.id]?.latestResult?.id, results[2].id)
        await runtime.stop()
        let decisions = await collectDecisions(from: alertStream)
        XCTAssertEqual(decisions, [.hostDown(hostID: host.id)])
    }

    func testRuntimeForwardsCadenceInputsToScheduler() async throws {
        let host = HostConfig(id: UUID(), displayName: "Cloudflare", address: "1.1.1.1", interval: .seconds(5), timeout: .seconds(1))
        let probe = RecordingProbe(results: [
            .success(hostID: host.id, latency: .milliseconds(10))
        ])
        let clock = ManualClock()
        let scheduler = MeasurementScheduler(
            probeFactory: StaticProbeFactory(probe: probe),
            clock: clock
        )
        let runtime = PingRuntime(
            hostStore: HostStore(defaultHosts: [host]),
            scheduler: scheduler
        )
        // Battery => 2x cadence: a 5s base interval becomes 10s. If the
        // forward became a no-op (the old assertion-free version of this
        // test would still pass), the second probe would fire at 5s.
        await runtime.setCadenceInputs(CadenceInputs(visibility: .activeUI, powerSource: .battery, isLowPowerMode: false, thermalTier: .nominal))
        await runtime.start()
        try await clock.waitForSleepers(atLeast: 1)
        let firstMeasurementCount = await probe.measurementCount
        XCTAssertEqual(firstMeasurementCount, 1)
        // Battery scales the 5s base interval to a 10s registered wake
        // deadline; this asserts the scheduler's actual deadline rather than
        // merely observing that no probe happened to run during a poll window.
        XCTAssertEqual(clock.durationUntilNextSleepDeadline, .seconds(10))

        clock.advance(by: .seconds(5))
        let remaining = clock.durationUntilNextSleepDeadline
        if let remaining {
            XCTAssertEqual(remaining, .seconds(5))
        }
        let afterBaseInterval = await probe.measurementCount
        XCTAssertEqual(afterBaseInterval, 1)

        clock.advance(by: .seconds(5))
        let scaledDeadline = ContinuousClock.now.advanced(by: .seconds(1))
        var afterScaledInterval = await probe.measurementCount
        while afterScaledInterval < 2, ContinuousClock.now < scaledDeadline {
            try await Task.sleep(for: .milliseconds(5))
            afterScaledInterval = await probe.measurementCount
        }
        XCTAssertEqual(afterScaledInterval, 2)

        await runtime.stop()
    }
}

private struct TestTimeout: Error {}

private func waitForHistorySamples(
    in runtime: PingRuntime,
    hostID: UUID,
    count: Int,
    timeout: Duration = .seconds(2)
) async throws -> [PingResult] {
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: timeout)
    while true {
        let samples = await runtime.historySamples(hostID: hostID, since: .distantPast)
        if samples.count >= count || clock.now >= deadline { return samples }
        try await Task.sleep(for: .milliseconds(1))
    }
}

/// Drains the alert stream once the runtime has been stopped (which finishes the
/// continuation) and flattens the decisions in publish order.
private func collectDecisions(from stream: AsyncStream<RuntimeAlertEvent>) async -> [AlertDecision] {
    var decisions: [AlertDecision] = []
    for await event in stream {
        decisions.append(contentsOf: event.decisions)
    }
    return decisions
}

private actor ProbeResultGate {
    private var released = true
    private var probeStarted = false
    private var measurementCountValue = 0

    func waitForRelease() async throws {
        measurementCountValue += 1
        probeStarted = true
        while !released {
            try Task.checkCancellation()
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    func hold() {
        released = false
        probeStarted = false
    }

    func release() {
        released = true
    }

    func waitUntilProbeStarted(timeout: Duration) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while ContinuousClock.now < deadline {
            if probeStarted { return true }
            if Task.isCancelled { return false }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return probeStarted
    }

    func measurementCount() -> Int {
        measurementCountValue
    }
}

private struct GatedSuccessProbeFactory: ProbeFactory {
    let gate: ProbeResultGate

    func makeProbe(for method: PingMethod) async -> any PingProbe {
        GatedSuccessProbe(gate: gate)
    }
}

private struct GatedSuccessProbe: PingProbe {
    let gate: ProbeResultGate

    func measure(_ host: HostConfig) async -> PingResult {
        do {
            try await gate.waitForRelease()
        } catch {
            return .failure(hostID: host.id, reason: .cancelled).withHostMetadata(from: host)
        }
        return .success(hostID: host.id, latency: .milliseconds(5)).withHostMetadata(from: host)
    }
}

private func firstResult(from stream: AsyncStream<PingResult>, timeout: Duration) async throws -> PingResult? {
    try await withThrowingTaskGroup(of: PingResult?.self) { group in
        group.addTask {
            var iterator = stream.makeAsyncIterator()
            return await iterator.next()
        }
        group.addTask {
            try await Task.sleep(for: timeout)
            throw TestTimeout()
        }
        let result = try await group.next() ?? nil
        group.cancelAll()
        return result
    }
}

private actor CountingProbeFactory: ProbeFactory {
    private let result: PingResult
    private(set) var createdProbeCount = 0

    init(result: PingResult) {
        self.result = result
    }

    func makeProbe(for method: PingMethod) async -> any PingProbe {
        createdProbeCount += 1
        return StaticProbe(result: result)
    }
}

private actor ProbeCancellationTracker {
    private(set) var cancellationCount = 0
    private var started = false

    func markStarted() { started = true }
    func markCancelled() { cancellationCount += 1 }

    func waitUntilMeasurementStarts() async throws {
        for _ in 0..<100 where !started {
            try await Task.sleep(for: .milliseconds(10))
        }
        if !started { throw TestTimeout() }
    }
}

private struct CancellationTrackingProbeFactory: ProbeFactory {
    let tracker: ProbeCancellationTracker

    func makeProbe(for method: PingMethod) async -> any PingProbe {
        CancellationTrackingProbe(tracker: tracker)
    }
}

private struct CancellationTrackingProbe: PingProbe {
    let tracker: ProbeCancellationTracker

    func measure(_ host: HostConfig) async -> PingResult {
        await tracker.markStarted()
        try? await Task.sleep(for: .seconds(60))
        // Record cancellation before the scheduler finishes joining the probe.
        if Task.isCancelled { await tracker.markCancelled() }
        return .failure(hostID: host.id, reason: .timeout)
    }
}

private actor ProbeAdmissionTracker {
    private var measuredIDs: [UUID] = []

    func record(_ hostID: UUID) {
        measuredIDs.append(hostID)
    }

    func measuredHostIDs() -> [UUID] { measuredIDs }

    func waitForHost(_ hostID: UUID, timeout: Duration) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while !measuredIDs.contains(hostID) {
            if ContinuousClock.now >= deadline || Task.isCancelled { return false }
            try? await Task.sleep(for: .milliseconds(2))
        }
        return true
    }
}

private struct AdmissionRecordingProbeFactory: ProbeFactory {
    let tracker: ProbeAdmissionTracker

    func makeProbe(for method: PingMethod) async -> any PingProbe {
        AdmissionRecordingProbe(tracker: tracker)
    }
}

private struct AdmissionRecordingProbe: PingProbe {
    let tracker: ProbeAdmissionTracker

    func measure(_ host: HostConfig) async -> PingResult {
        await tracker.record(host.id)
        return .success(hostID: host.id, latency: .milliseconds(5)).withHostMetadata(from: host)
    }
}

private struct StaticProbe: PingProbe {
    let result: PingResult

    func measure(_ host: HostConfig) async -> PingResult {
        result.withHostMetadata(from: host)
    }
}

private struct DelayedProbeFactory: ProbeFactory {
    let delay: Duration

    func makeProbe(for method: PingMethod) async -> any PingProbe {
        DelayedProbe(delay: delay)
    }
}

private struct DelayedProbe: PingProbe {
    let delay: Duration

    func measure(_ host: HostConfig) async -> PingResult {
        try? await Task.sleep(for: delay)
        return .success(hostID: host.id, latency: .milliseconds(12)).withHostMetadata(from: host)
    }
}

private struct HostSensitiveProbeFactory: ProbeFactory {
    let hangingAddress: String

    func makeProbe(for method: PingMethod) async -> any PingProbe {
        HostSensitiveProbe(hangingAddress: hangingAddress)
    }
}

private struct HostSensitiveProbe: PingProbe {
    let hangingAddress: String

    func measure(_ host: HostConfig) async -> PingResult {
        if host.address == hangingAddress {
            try? await Task.sleep(for: .seconds(60))
            return .failure(hostID: host.id, reason: .cancelled).withHostMetadata(from: host)
        }
        return .success(hostID: host.id, latency: .milliseconds(12)).withHostMetadata(from: host)
    }
}

private struct RestartCleanupProbeFactory: ProbeFactory {
    let tracker: RestartCleanupTracker
    let cleanupDelay: Duration

    func makeProbe(for method: PingMethod) async -> any PingProbe {
        RestartCleanupProbe(tracker: tracker, cleanupDelay: cleanupDelay)
    }
}

private struct RestartCleanupProbe: PingProbe {
    let tracker: RestartCleanupTracker
    let cleanupDelay: Duration

    func measure(_ host: HostConfig) async -> PingResult {
        if await tracker.isOldHost(host.id) {
            await tracker.oldProbeStarted()
            do {
                try await Task.sleep(for: .seconds(60))
            } catch {
                await runtimeTestUncancellableSleep(for: cleanupDelay)
                await tracker.oldProbeCleanupFinished()
            }
            return .failure(hostID: host.id, reason: .cancelled).withHostMetadata(from: host)
        }
        await tracker.newProbeStarted()
        return .success(hostID: host.id, latency: .milliseconds(12)).withHostMetadata(from: host)
    }
}

private actor RestartCleanupTracker {
    private let oldHostID: UUID
    private var oldStarted = false
    private var oldCleanupFinished = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private(set) var newStartedAfterOldCleanup = false

    init(oldHostID: UUID) {
        self.oldHostID = oldHostID
    }

    func isOldHost(_ hostID: UUID) -> Bool {
        hostID == oldHostID
    }

    func oldProbeStarted() {
        oldStarted = true
        startWaiters.forEach { $0.resume() }
        startWaiters.removeAll()
    }

    func waitUntilOldProbeStarts() async {
        guard !oldStarted else { return }
        await withCheckedContinuation { continuation in
            startWaiters.append(continuation)
        }
    }

    func oldProbeCleanupFinished() {
        oldCleanupFinished = true
    }

    func newProbeStarted() {
        newStartedAfterOldCleanup = oldCleanupFinished
    }
}

private struct StrictSchedulerJoinProbeFactory: ProbeFactory {
    let tracker: StrictSchedulerJoinTracker

    func makeProbe(for method: PingMethod) async -> any PingProbe {
        StrictSchedulerJoinProbe(tracker: tracker)
    }
}

private struct StrictSchedulerJoinProbe: PingProbe {
    let tracker: StrictSchedulerJoinTracker

    func measure(_ host: HostConfig) async -> PingResult {
        guard await tracker.isOldHost(host.id) else {
            await tracker.newProbeStarted()
            return .success(hostID: host.id, latency: .milliseconds(12)).withHostMetadata(from: host)
        }

        await tracker.oldProbeStarted()
        await withTaskCancellationHandler {
            await tracker.waitForOldCleanupRelease()
        } onCancel: {
            Task { await tracker.oldCancellationStarted() }
        }
        await tracker.oldCleanupFinished()
        return .failure(hostID: host.id, reason: .cancelled).withHostMetadata(from: host)
    }
}

private actor StrictSchedulerJoinTracker {
    private let oldHostID: UUID
    private(set) var didNewProbeStart = false
    private(set) var newStartedAfterOldCleanup = false
    private var oldStarted = false
    private var oldCancellationDidStart = false
    private var oldCleanupDidFinish = false
    private var oldStartWaiters: [CheckedContinuation<Void, Never>] = []
    private var oldCancellationWaiters: [CheckedContinuation<Void, Never>] = []
    private var oldCleanupReleaseWaiters: [CheckedContinuation<Void, Never>] = []
    private var oldCleanupReleased = false

    init(oldHostID: UUID) {
        self.oldHostID = oldHostID
    }

    func isOldHost(_ hostID: UUID) -> Bool {
        hostID == oldHostID
    }

    func oldProbeStarted() {
        oldStarted = true
        oldStartWaiters.forEach { $0.resume() }
        oldStartWaiters.removeAll()
    }

    func oldCancellationStarted() {
        oldCancellationDidStart = true
        oldCancellationWaiters.forEach { $0.resume() }
        oldCancellationWaiters.removeAll()
    }

    func oldCleanupFinished() {
        oldCleanupDidFinish = true
    }

    func newProbeStarted() {
        didNewProbeStart = true
        newStartedAfterOldCleanup = oldCleanupDidFinish
    }

    @discardableResult
    func waitUntilOldProbeStarts(timeout: Duration = .seconds(1)) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while !oldStarted {
            if ContinuousClock.now >= deadline || Task.isCancelled { return false }
            try? await Task.sleep(for: .milliseconds(2))
        }
        return true
    }

    @discardableResult
    func waitUntilOldCancellationStarts(timeout: Duration = .seconds(1)) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while !oldCancellationDidStart {
            if ContinuousClock.now >= deadline || Task.isCancelled { return false }
            try? await Task.sleep(for: .milliseconds(2))
        }
        return true
    }

    func waitForOldCleanupRelease() async {
        guard !oldCleanupReleased else { return }
        await withCheckedContinuation { continuation in
            oldCleanupReleaseWaiters.append(continuation)
        }
    }

    func releaseOldCleanup() {
        oldCleanupReleased = true
        oldCleanupReleaseWaiters.forEach { $0.resume() }
        oldCleanupReleaseWaiters.removeAll()
    }
}

private actor SchedulerCallState {
    private(set) var didReturn = false

    func recordReturn() {
        didReturn = true
    }
}

private func stopRuntime(
    _ runtime: isolated PingRuntime,
    started: XCTestExpectation,
    measurementsOnly: Bool = false
) async {
    // The signal and stop's synchronous prefix run on the same actor, so a
    // later lifecycle call cannot overtake the deferred stop request.
    started.fulfill()
    if measurementsOnly {
        await runtime.stopMeasurements()
    } else {
        await runtime.stop()
    }
}

private actor ResetProbeCleanupGate {
    private var released = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        guard !released else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func release() {
        released = true
        waiters.forEach { $0.resume() }
        waiters.removeAll()
    }
}

private struct ResetJoinProbeFactory: ProbeFactory {
    let started: XCTestExpectation
    let cancellationStarted: XCTestExpectation
    let cleanupGate: ResetProbeCleanupGate
    let cleanupFinished: SchedulerCallState

    func makeProbe(for method: PingMethod) async -> any PingProbe {
        ResetJoinProbe(
            started: started, cancellationStarted: cancellationStarted,
            cleanupGate: cleanupGate, cleanupFinished: cleanupFinished
        )
    }
}

private struct ResetJoinProbe: PingProbe {
    let started: XCTestExpectation
    let cancellationStarted: XCTestExpectation
    let cleanupGate: ResetProbeCleanupGate
    let cleanupFinished: SchedulerCallState

    func measure(_ host: HostConfig) async -> PingResult {
        started.fulfill()
        await withTaskCancellationHandler {
            await cleanupGate.wait()
        } onCancel: {
            cancellationStarted.fulfill()
        }
        await cleanupFinished.recordReturn()
        return .failure(hostID: host.id, reason: .cancelled)
    }
}

private func runtimeTestUncancellableSleep(for duration: Duration) async {
    let nanoseconds = max(0, UInt64(duration.seconds * 1_000_000_000))
    await withCheckedContinuation { continuation in
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + .nanoseconds(Int(nanoseconds))) {
            continuation.resume()
        }
    }
}

private struct HangingProbeFactory: ProbeFactory {
    func makeProbe(for method: PingMethod) async -> any PingProbe {
        HangingProbe()
    }
}

private struct ConcurrentProbeFactory: ProbeFactory {
    let delay: Duration
    let tracker: ConcurrentProbeTracker

    func makeProbe(for method: PingMethod) async -> any PingProbe {
        ConcurrentProbe(delay: delay, tracker: tracker)
    }
}

private struct ConcurrentProbe: PingProbe {
    private let delay: Duration
    private let tracker: ConcurrentProbeTracker

    init(delay: Duration, tracker: ConcurrentProbeTracker) {
        self.delay = delay
        self.tracker = tracker
    }

    func measure(_ host: HostConfig) async -> PingResult {
        await tracker.started()
        try? await Task.sleep(for: delay)
        await tracker.finished()
        return .success(hostID: host.id, latency: .milliseconds(5)).withHostMetadata(from: host)
    }
}

private actor ConcurrentProbeTracker {
    private var activeMeasurements = 0
    private(set) var maxConcurrentMeasurements = 0

    func started() {
        activeMeasurements += 1
        maxConcurrentMeasurements = max(maxConcurrentMeasurements, activeMeasurements)
    }

    func finished() {
        activeMeasurements -= 1
    }
}

/// Returns an instant success for the first `limit` measurements of each host,
/// then hangs, so a test can bound exactly how many results a scheduler run
/// produces per host.
private struct LimitedBurstProbeFactory: ProbeFactory {
    let probe: LimitedBurstProbe

    init(limit: Int) {
        probe = LimitedBurstProbe(limit: limit)
    }

    func makeProbe(for method: PingMethod) async -> any PingProbe {
        probe
    }
}

private actor LimitedBurstProbe: PingProbe {
    private let limit: Int
    private var countsByHost: [UUID: Int] = [:]

    init(limit: Int) {
        self.limit = limit
    }

    func measure(_ host: HostConfig) async -> PingResult {
        guard countsByHost[host.id, default: 0] < limit else {
            try? await Task.sleep(for: .seconds(60))
            return .failure(hostID: host.id, reason: .cancelled).withHostMetadata(from: host)
        }
        countsByHost[host.id, default: 0] += 1
        return .success(hostID: host.id, latency: .milliseconds(5)).withHostMetadata(from: host)
    }
}

private final class ImmediateClock: Clock, @unchecked Sendable {
    struct Instant: InstantProtocol, Comparable {
        let offset: Duration

        func advanced(by duration: Duration) -> Instant {
            Instant(offset: offset + duration)
        }

        func duration(to other: Instant) -> Duration {
            other.offset - offset
        }

        static func < (lhs: Instant, rhs: Instant) -> Bool {
            lhs.offset < rhs.offset
        }
    }

    var now: Instant { Instant(offset: .zero) }
    var minimumResolution: Duration { .zero }

    func sleep(until deadline: Instant, tolerance: Duration?) async throws {
        try Task.checkCancellation()
    }
}

private struct HangingProbe: PingProbe {
    func measure(_ host: HostConfig) async -> PingResult {
        try? await Task.sleep(for: .seconds(60))
        return .failure(hostID: host.id, reason: .cancelled).withHostMetadata(from: host)
    }
}

private actor DeleteGatedHistoryStore: PingHistoryStore {
    private var deleteAllStarted = false
    private var startWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseRequested = false
    private var releaseContinuation: CheckedContinuation<Void, Never>?
    private var stored: [PingResult] = []

    func append(_ result: PingResult) async {
        stored.append(result)
    }

    func samples(hostID: UUID, since: Date, limit: Int) async -> [PingResult] {
        Array(stored.filter { $0.hostID == hostID && $0.timestamp >= since }.prefix(limit))
    }

    func latestSamples(hostID: UUID, since: Date, limit: Int) async -> [PingResult] {
        Array(stored
            .filter { $0.hostID == hostID && $0.timestamp >= since }
            .sorted { $0.timestamp > $1.timestamp }
            .prefix(max(1, limit)))
    }

    func prune(olderThan cutoff: Date) async {
        stored.removeAll { $0.timestamp < cutoff }
    }

    func deleteAll() async {
        deleteAllStarted = true
        let waiters = startWaiters
        startWaiters.removeAll()
        waiters.forEach { $0.resume() }
        if !releaseRequested {
            await withCheckedContinuation { continuation in
                if releaseRequested {
                    continuation.resume()
                } else {
                    releaseContinuation = continuation
                }
            }
        }
        stored.removeAll()
    }

    func waitForDeleteAllStart(timeout: Duration) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while !deleteAllStarted {
            if ContinuousClock.now >= deadline || Task.isCancelled { return false }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return true
    }

    func releaseDeleteAll() {
        releaseRequested = true
        let continuation = releaseContinuation
        releaseContinuation = nil
        continuation?.resume()
    }
}

private actor QueueGatedHistoryStore: PingHistoryStore {
    private var deleteAllCalls = 0
    private var released = false
    private var deleteAllContinuations: [CheckedContinuation<Void, Never>] = []

    func append(_ result: PingResult) async {}
    func samples(hostID: UUID, since: Date, limit: Int) async -> [PingResult] { [] }
    func latestSamples(hostID: UUID, since: Date, limit: Int) async -> [PingResult] { [] }
    func prune(olderThan cutoff: Date) async {}
    func deleteAll() async {
        deleteAllCalls += 1
        guard !released else { return }
        await withCheckedContinuation { continuation in
            if released {
                continuation.resume()
            } else {
                deleteAllContinuations.append(continuation)
            }
        }
    }

    func deleteAllCount() -> Int { deleteAllCalls }

    func releaseAll() {
        released = true
        let continuations = deleteAllContinuations
        deleteAllContinuations.removeAll()
        continuations.forEach { $0.resume() }
    }
}

private func recordLifecycleEvents(of runtime: PingRuntime) async -> RuntimeLifecycleEventRecorder {
    let recorder = RuntimeLifecycleEventRecorder()
    await runtime.setLifecycleTestEventHandlerForTesting { event in
        recorder.record(event)
    }
    return recorder
}

@discardableResult
private func waitForLifecycleEvent(
    _ expected: RuntimeLifecycleTestEvent,
    in recorder: RuntimeLifecycleEventRecorder,
    file: StaticString = #filePath,
    line: UInt = #line
) async -> Bool {
    let observed = await recorder.wait(for: expected)
    XCTAssertTrue(observed, "expected lifecycle event \(expected)", file: file, line: line)
    return observed
}

private final class RuntimeLifecycleEventRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [RuntimeLifecycleTestEvent] = []
    private var trace: [String] = []

    func record(_ event: RuntimeLifecycleTestEvent) {
        lock.withLock {
            events.append(event)
            trace.append("event:\(event)")
        }
    }

    func recordToken(_ token: String) {
        lock.withLock { trace.append(token) }
    }

    func traceSnapshot() -> [String] {
        lock.withLock { trace }
    }

    func wait(for expected: RuntimeLifecycleTestEvent, timeout: Duration = .seconds(2)) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while true {
            if lock.withLock({ if let index = events.firstIndex(of: expected) {
                events.remove(at: index)
                return true
            }
            return false }) {
                return true
            }
            if ContinuousClock.now >= deadline { return false }
            try? await Task.sleep(for: .milliseconds(2))
        }
    }
}

private actor CompletionFlag {
    private var value = false

    func set() { value = true }
    func isSet() -> Bool { value }
}

private actor RuntimeStreamFinishObserver {
    private var finished = false
    private var receivedSnapshots = 0
    private var receivedHostNames: Set<String> = []
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func observeSnapshots(_ stream: AsyncStream<RuntimeSnapshot>) {
        Task {
            var iterator = stream.makeAsyncIterator()
            while let snapshot = await iterator.next() {
                receivedSnapshots += 1
                receivedHostNames.formUnion(snapshot.hosts.map(\.displayName))
            }
            self.markFinished()
        }
    }

    private func markFinished() {
        finished = true
        let pending = waiters
        waiters.removeAll()
        pending.forEach { $0.resume() }
    }

    func isFinished() -> Bool {
        finished
    }

    func snapshotCount() -> Int {
        receivedSnapshots
    }

    func waitForHostName(_ name: String, timeout: Duration) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while !receivedHostNames.contains(name) {
            if ContinuousClock.now >= deadline { return false }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return true
    }

    func waitForSnapshotCount(atLeast count: Int, timeout: Duration) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while receivedSnapshots < count {
            if ContinuousClock.now >= deadline { return false }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return true
    }

    func waitUntilFinished(timeout: Duration) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while !finished {
            if ContinuousClock.now >= deadline { return false }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return true
    }
}

private final class LockedLogBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []

    func append(_ line: String) {
        lock.withLock { lines.append(line) }
    }

    func snapshot() -> [String] {
        lock.withLock { lines }
    }
}

private actor DelayedHistoryStore: PingHistoryStore {
    private let appendDelay: Duration
    private var stored: [PingResult] = []

    init(appendDelay: Duration) {
        self.appendDelay = appendDelay
    }

    func append(_ result: PingResult) async {
        await append([result])
    }

    func append(_ results: [PingResult]) async {
        try? await Task.sleep(for: appendDelay)
        stored.append(contentsOf: results)
    }

    func samples(hostID: UUID, since: Date, limit: Int) async -> [PingResult] {
        Array(stored.filter { $0.hostID == hostID && $0.timestamp >= since }.prefix(limit))
    }

    func latestSamples(hostID: UUID, since: Date, limit: Int) async -> [PingResult] {
        Array(stored
            .filter { $0.hostID == hostID && $0.timestamp >= since }
            .sorted { $0.timestamp > $1.timestamp }
            .prefix(max(1, limit)))
    }

    func prune(olderThan cutoff: Date) async {
        stored.removeAll { $0.timestamp < cutoff }
    }

    func deleteAll() async {
        stored.removeAll()
    }
}

private actor ControlledHistoryStore: PingHistoryStore {
    private(set) var appendCount = 0
    private var stored: [PingResult] = []
    private var isReleased = false
    private var appendCancelled = false
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func append(_ result: PingResult) async {
        await append([result])
    }

    func append(_ results: [PingResult]) async {
        appendCount += 1
        if !isReleased {
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    if isReleased {
                        continuation.resume()
                    } else {
                        releaseWaiters.append(continuation)
                    }
                }
            } onCancel: {
                Task { await self.noteAppendCancelled() }
            }
        }
        stored.append(contentsOf: results)
    }

    private func noteAppendCancelled() {
        appendCancelled = true
    }

    func waitForAppendCancellation(timeout: Duration) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while !appendCancelled {
            if ContinuousClock.now >= deadline || Task.isCancelled { return false }
            try? await Task.sleep(for: .milliseconds(2))
        }
        return true
    }

    func samples(hostID: UUID, since: Date, limit: Int) async -> [PingResult] {
        Array(stored.filter { $0.hostID == hostID && $0.timestamp >= since }.prefix(limit))
    }

    func latestSamples(hostID: UUID, since: Date, limit: Int) async -> [PingResult] {
        Array(stored
            .filter { $0.hostID == hostID && $0.timestamp >= since }
            .sorted { $0.timestamp > $1.timestamp }
            .prefix(max(1, limit)))
    }

    func prune(olderThan cutoff: Date) async {
        stored.removeAll { $0.timestamp < cutoff }
    }

    func deleteAll() async {
        stored.removeAll()
    }

    func waitForAppendCount(_ count: Int, timeout: Duration = .seconds(1)) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while appendCount < count {
            if ContinuousClock.now >= deadline || Task.isCancelled { return false }
            try? await Task.sleep(for: .milliseconds(2))
        }
        return true
    }

    func releaseAppends() {
        isReleased = true
        let waiters = releaseWaiters
        releaseWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }
}

private actor SuspendedResetHistoryStore: PingHistoryStore {
    private(set) var deletionCount = 0
    private var appendCount = 0
    private var stored: [PingResult] = []
    private var isReleased = false
    private var appendsReleased: Bool
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []
    private var appendReleaseWaiters: [CheckedContinuation<Void, Never>] = []

    init(suspendsAppends: Bool = false) {
        appendsReleased = !suspendsAppends
    }

    func append(_ result: PingResult) async {
        appendCount += 1
        if !appendsReleased {
            await withCheckedContinuation { appendReleaseWaiters.append($0) }
        }
        stored.append(result)
    }

    func samples(hostID: UUID, since: Date, limit: Int) async -> [PingResult] {
        Array(stored.filter { $0.hostID == hostID && $0.timestamp >= since }.prefix(limit))
    }

    func latestSamples(hostID: UUID, since: Date, limit: Int) async -> [PingResult] {
        Array(stored
            .filter { $0.hostID == hostID && $0.timestamp >= since }
            .sorted { $0.timestamp > $1.timestamp }
            .prefix(max(1, limit)))
    }

    func prune(olderThan cutoff: Date) async {
        stored.removeAll { $0.timestamp < cutoff }
    }

    func deleteAll() async {
        deletionCount += 1
        if !isReleased {
            await withCheckedContinuation { releaseWaiters.append($0) }
        }
        stored.removeAll()
    }

    func waitUntilDeletionStarts(timeout: Duration = .seconds(1)) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while deletionCount == 0 {
            if clock.now >= deadline { throw TestTimeout() }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    func releaseDeletions() {
        isReleased = true
        releaseWaiters.forEach { $0.resume() }
        releaseWaiters.removeAll()
    }

    func waitUntilAppendStarts(timeout: Duration = .seconds(1)) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while appendCount == 0 {
            if clock.now >= deadline { throw TestTimeout() }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    func releaseAppends() {
        appendsReleased = true
        appendReleaseWaiters.forEach { $0.resume() }
        appendReleaseWaiters.removeAll()
    }
}
