import XCTest
@testable import PingScopeCore

final class UnsupportedHostMethodTests: XCTestCase {
    func testHostTesterRejectsUnsupportedMethodBeforeCreatingProbe() async throws {
        let foreign = try foreignHost()
        let supported = HostConfig(displayName: "Supported", address: "supported.example")
        let probe = MethodEligibilityRecordingProbe()
        let factory = MethodEligibilityRecordingFactory(probe: probe)
        let tester = HostTester(probeFactory: factory)

        let foreignResult = await tester.test(foreign)
        let supportedResult = await tester.test(supported)
        let requestedMethods = await factory.requestedMethods
        let measuredHostIDs = await probe.measuredHostIDs

        XCTAssertFalse(foreignResult.isSuccess)
        XCTAssertEqual(foreignResult.failureReason, .unsupportedMethod)
        XCTAssertEqual(foreignResult.methodRawValue, foreign.probeConfigurationMethodKey)
        XCTAssertEqual(foreignResult.hostID, foreign.id)
        XCTAssertEqual(foreignResult.address, foreign.address)
        XCTAssertTrue(supportedResult.isSuccess)
        XCTAssertEqual(requestedMethods, [.tcp])
        XCTAssertEqual(measuredHostIDs, [supported.id])
    }

    func testTimeoutProbeRejectsUnsupportedMethodBeforeCallingWrappedProbe() async throws {
        let foreign = try foreignHost()
        let supported = HostConfig(displayName: "Supported", address: "supported.example")
        let wrapped = MethodEligibilityRecordingProbe()
        let probe = TimeoutProbe(wrapping: wrapped)

        let foreignResult = await probe.measure(foreign)
        let supportedResult = await probe.measure(supported)
        let measuredHostIDs = await wrapped.measuredHostIDs

        XCTAssertFalse(foreignResult.isSuccess)
        XCTAssertEqual(foreignResult.failureReason, .unsupportedMethod)
        XCTAssertEqual(foreignResult.methodRawValue, foreign.probeConfigurationMethodKey)
        XCTAssertTrue(supportedResult.isSuccess)
        XCTAssertEqual(measuredHostIDs, [supported.id])
    }

    func testUnsupportedMethodDoesNotCountTowardInternetLossAggregate() throws {
        let first = HostConfig(displayName: "First", address: "first.example")
        let second = HostConfig(displayName: "Second", address: "second.example")
        let foreign = try foreignHost()
        let healthByHost = Dictionary(uniqueKeysWithValues: [first, second].map { host in
            var health = HostHealth(hostID: host.id, thresholds: host.thresholds)
            health.ingest(.failure(hostID: host.id, reason: .timeout))
            return (host.id, health)
        })
        var coordinator = BroadOutageAlertCoordinator()

        let candidate = coordinator.aggregateCandidate(
            hosts: [first, foreign, second],
            healthByHost: healthByHost,
            rules: NotificationRuleSet()
        )

        guard case let .internetLoss(results) = candidate else {
            return XCTFail("an unsupported saved host must not block the supported hosts' outage")
        }
        XCTAssertEqual(Set(results.map(\.hostID)), [first.id, second.id])
    }

    func testSchedulerMeasuresSupportedHostAndExcludesUnsupportedSavedHost() async throws {
        let foreign = try foreignHost()
        let supported = HostConfig(displayName: "Supported", address: "supported.example", interval: .seconds(60))
        let probe = MethodEligibilityRecordingProbe()
        let factory = MethodEligibilityRecordingFactory(probe: probe)
        let selection = SynchronousFirstResult<String>()
        defer { selection.finish("selection was not observed") }
        let scheduler = MeasurementScheduler(probeFactory: factory, logger: { message in
            if message.hasPrefix("scheduler start ") { selection.finish(message) }
        })
        addTeardownBlock {
            let stopped = await TimeoutRace.run(.seconds(3)) { await scheduler.stop() }
            guard case .success = stopped else { return XCTFail("scheduler cleanup must finish") }
        }

        let stream = await scheduler.start(hosts: [foreign, supported])
        let selectionOutcome = await TimeoutRace.run(.seconds(3)) { await selection.value() }
        let resultOutcome = await TimeoutRace.run(.seconds(3)) {
            var iterator = stream.makeAsyncIterator()
            return await iterator.next()
        }
        let stopped = await TimeoutRace.run(.seconds(3)) { await scheduler.stop() }
        guard case .success = stopped,
              case let .success(selectionMessage) = selectionOutcome,
              case let .success(result) = resultOutcome else {
            return XCTFail("the supported measurement and scheduler shutdown must complete")
        }
        let measuredHostIDs = await probe.measuredHostIDs
        XCTAssertEqual(result?.hostID, supported.id)
        XCTAssertEqual(measuredHostIDs, [supported.id])
        // Selection is synchronous and makes exclusion deterministic even if
        // an erroneously created task has not run before shutdown cancels it.
        XCTAssertTrue(selectionMessage.contains("measurable=1 "))
        XCTAssertTrue(selectionMessage.contains("unsupported=1 "))
        XCTAssertTrue(foreign.isEnabled, "measurement filtering must not rewrite persisted intent")
    }

    func testChangingKnownMethodToForeignClearsOldHealthForLocalAndAcceptedEdits() async throws {
        for useAcceptedState in [false, true] {
            let known = HostConfig(displayName: "Known", address: "same.example")
            var presentationEdit = known
            presentationEdit.displayName = "Renamed"
            let renamed = presentationEdit
            let foreign = try foreignHost(basedOn: renamed, removePort: false)
            let probe = MethodEligibilityRecordingProbe()
            let runtime = PingRuntime(
                hostStore: HostStore(defaultHosts: [known]),
                scheduler: MeasurementScheduler(probeFactory: MethodEligibilityRecordingFactory(probe: probe))
            )
            addTeardownBlock {
                let stopped = await TimeoutRace.run(.seconds(3)) { await runtime.stop() }
                guard case .success = stopped else { return XCTFail("runtime cleanup must finish") }
            }
            let result = PingResult.success(hostID: known.id, latency: .milliseconds(8)).withHostMetadata(from: known)

            let outcome = await TimeoutRace.run(.seconds(3)) {
                await runtime.ingest(result)
                await runtime.upsertHost(renamed)
                let afterRename = await runtime.currentSnapshot()
                if useAcceptedState {
                    _ = await runtime.reconcileAcceptedHostState(SharedHostStoreState(hosts: [foreign]))
                } else {
                    await runtime.upsertHost(foreign)
                }
                return (afterRename, await runtime.currentSnapshot())
            }
            guard case let .success((afterRename, afterForeignEdit)) = outcome else {
                return XCTFail("host replacement must finish without probing the unsupported method")
            }

            XCTAssertEqual(afterRename.healthByHost[known.id]?.latestResult?.id, result.id)
            XCTAssertEqual(afterRename.samplesByHost[known.id]?.samples.map(\.id), [result.id])
            XCTAssertEqual(afterForeignEdit.hosts, [foreign])
            XCTAssertEqual(afterForeignEdit.healthByHost[known.id]?.status, .noData)
            XCTAssertNil(afterForeignEdit.healthByHost[known.id]?.latestResult)
            XCTAssertEqual(afterForeignEdit.samplesByHost[known.id]?.samples, [])
            let measuredHostIDs = await probe.measuredHostIDs
            XCTAssertTrue(measuredHostIDs.isEmpty)
        }
    }

    private func foreignHost(
        basedOn host: HostConfig = HostConfig(displayName: "Future", address: "future.example"),
        removePort: Bool = true
    ) throws -> HostConfig {
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(host)) as? [String: Any])
        object["method"] = "future-transport"
        if removePort { object.removeValue(forKey: "port") }
        return try JSONDecoder().decode(HostConfig.self, from: JSONSerialization.data(withJSONObject: object))
    }
}

private actor MethodEligibilityRecordingProbe: PingProbe {
    private(set) var measuredHostIDs: [UUID] = []

    func measure(_ host: HostConfig) async -> PingResult {
        measuredHostIDs.append(host.id)
        return .success(hostID: host.id, latency: .milliseconds(1)).withHostMetadata(from: host)
    }
}

private actor MethodEligibilityRecordingFactory: ProbeFactory {
    private let probe: MethodEligibilityRecordingProbe
    private(set) var requestedMethods: [PingMethod] = []

    init(probe: MethodEligibilityRecordingProbe) {
        self.probe = probe
    }

    func makeProbe(for method: PingMethod) async -> any PingProbe {
        requestedMethods.append(method)
        return probe
    }
}
