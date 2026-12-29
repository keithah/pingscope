import XCTest
@testable import PingScopeCore

final class HostTestingTests: XCTestCase {
    func testHostTesterMeasuresDraftWithoutMutatingStore() async {
        let host = HostConfig(displayName: "Example", address: "example.com")
        let store = HostStore(defaultHosts: [.defaultInternet])
        let factory = SingleProbeFactory(result: .success(hostID: host.id, latency: .milliseconds(18)))
        let tester = HostTester(probeFactory: factory)

        let result = await tester.test(host)
        let storedHosts = await store.hosts()

        XCTAssertEqual(result.latency?.milliseconds, 18)
        XCTAssertEqual(result.address, host.address)
        XCTAssertEqual(storedHosts.map(\.displayName), ["Cloudflare DNS"])
    }

    func testHostTesterRefusesForeignMethodWithoutProbing() async throws {
        let host = HostConfig(displayName: "Future", address: "future.example", method: .tcp, port: 443)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(host)) as? [String: Any])
        object["method"] = "quic"
        let foreign = try JSONDecoder().decode(
            HostConfig.self,
            from: JSONSerialization.data(withJSONObject: object)
        )
        let probe = RecordingProbe(results: [
            .success(hostID: foreign.id, latency: .milliseconds(5))
        ])
        let tester = HostTester(probeFactory: StaticProbeFactory(probe: probe))

        let result = await tester.test(foreign)

        XCTAssertNil(result.latency)
        XCTAssertEqual(result.failureReason, .unsupportedMethod)
        XCTAssertEqual(result.metadata.note, "Host method is not supported by this version")
        let measurements = await probe.measurementCount
        XCTAssertEqual(measurements, 0, "a foreign method must not be probed with the TCP fallback")
    }

    func testGatewayDetectorParsesDefaultGatewayFromRouteOutput() {
        let output = """
           route to: default
        destination: default
               mask: default
            gateway: 192.168.1.1
          interface: en0
        """

        let gateway = DefaultGatewayDetector.parse(routeOutput: output)

        XCTAssertEqual(gateway, "192.168.1.1")
    }

    func testGatewayDetectorBuildsDefaultGatewayHost() {
        let host = DefaultGatewayDetector.gatewayHost(address: "192.168.1.1")

        XCTAssertEqual(host.displayName, "Default Gateway")
        XCTAssertEqual(host.address, "192.168.1.1")
        XCTAssertEqual(host.tier, .localGateway)
        XCTAssertEqual(host.method, .icmp)
        XCTAssertNil(host.port)
        XCTAssertEqual(BuildFlavor.appStore.normalizedHost(host).method, .tcp)
        XCTAssertTrue(host.requiresLocalNetworkPermission)
    }

    func testGatewayEndpointResolverFallsBackToUDPWhenTCPAndHTTPSDoNotRespond() async throws {
        let factory = CandidateProbeFactory(successfulCandidate: .init(method: .udp, port: 53))
        let resolver = DefaultGatewayEndpointResolver(probeFactory: factory)

        let resolved = await resolver.resolve(address: "192.168.1.1")
        let host = try XCTUnwrap(resolved)

        XCTAssertEqual(host.displayName, "Default Gateway")
        XCTAssertEqual(host.address, "192.168.1.1")
        XCTAssertEqual(host.tier, .localGateway)
        XCTAssertEqual(host.method, .udp)
        XCTAssertEqual(host.port, 53)
        // The factory holds the UDP win until every candidate has recorded,
        // so the losers cannot be cancelled out of their measurement and
        // this full-set assertion is deterministic.
        let measuredCandidates = await factory.measuredCandidates
        XCTAssertEqual(Set(measuredCandidates), [
            .init(method: .tcp, port: 80),
            .init(method: .tcp, port: 443),
            .init(method: .https, port: 443),
            .init(method: .udp, port: 53)
        ])
        XCTAssertEqual(measuredCandidates.count, 4)
    }

    func testGatewayEndpointResolverUsesFirstResponsiveCandidate() async throws {
        let factory = CandidateProbeFactory(successfulCandidate: .init(method: .tcp, port: 443))
        let resolver = DefaultGatewayEndpointResolver(probeFactory: factory)

        let resolved = await resolver.resolve(address: "192.168.1.1")
        let host = try XCTUnwrap(resolved)

        XCTAssertEqual(host.method, .tcp)
        XCTAssertEqual(host.port, 443)
        let measuredCandidates = await factory.measuredCandidates
        XCTAssertTrue(measuredCandidates.contains(.init(method: .tcp, port: 443)))
    }

    func testGatewayEndpointResolverReturnsNilWhenCancelledDuringTaskGroupDrain() async throws {
        let factory = GatewayCancellationTestFactory()
        let resolver = DefaultGatewayEndpointResolver(probeFactory: factory)
        let task = Task {
            await resolver.resolve(address: "192.168.1.1")
        }
        let successReturned = await factory.waitUntilSuccessReturned(timeout: .seconds(2))
        guard successReturned else {
            task.cancel()
            await factory.releaseOthers()
            _ = await task.value
            return XCTFail("winning probe did not return before the deadline")
        }
        // Wait until group.cancelAll() has actually cancelled the losing
        // probes, proving the outer cancel lands while the group is draining.
        let losersCancelled = await factory.waitUntilOthersCancelled(timeout: .seconds(2))
        guard losersCancelled else {
            task.cancel()
            await factory.releaseOthers()
            _ = await task.value
            return XCTFail("losing probes did not observe group.cancelAll() before the deadline")
        }
        task.cancel()
        await factory.releaseOthers()
        let resolved = await task.value
        XCTAssertNil(resolved, "cancellation while the task group drains must not return a host")
    }

    func testGatewayEndpointResolverFallsBackToTCP80WhenNothingResponds() async throws {
        let factory = CandidateProbeFactory(successfulCandidate: nil)
        let resolver = DefaultGatewayEndpointResolver(probeFactory: factory)

        let resolved = await resolver.resolve(address: "192.168.1.1")
        let host = try XCTUnwrap(resolved)

        XCTAssertEqual(host.method, .tcp)
        XCTAssertEqual(host.port, 80)
        let measuredCandidates = await factory.measuredCandidates
        XCTAssertEqual(Set(measuredCandidates), [
            .init(method: .tcp, port: 80),
            .init(method: .tcp, port: 443),
            .init(method: .https, port: 443),
            .init(method: .udp, port: 53)
        ])
        XCTAssertEqual(measuredCandidates.count, 4)
    }

    func testStarlinkDishDetectorReturnsDefaultDishWhenStatusSucceeds() async {
        let detector = StarlinkDishDetector(statusClient: StubStarlinkStatusClient(status: StarlinkStatus(
            popPingLatencyMilliseconds: 42,
            telemetry: StarlinkTelemetry(state: "CONNECTED")
        )), hosts: [.defaultStarlinkDish])

        let outcome = await detector.detectionOutcome(timeout: .milliseconds(100))

        XCTAssertEqual(outcome, .detected(.defaultStarlinkDish))
    }

    func testStarlinkDishDetectorTreatsUnavailableCandidatesAsNotFound() async {
        let detector = StarlinkDishDetector(statusClient: UnavailableStarlinkStatusClient())

        let outcome = await detector.detectionOutcome(timeout: .milliseconds(100))

        XCTAssertEqual(outcome, .notFound)
    }

    func testStarlinkDishDetectorReportsUnexpectedFailureSeparatelyFromConfirmedMiss() async {
        let detector = StarlinkDishDetector(statusClient: InvalidStarlinkStatusClient())

        let outcome = await detector.detectionOutcome(timeout: .milliseconds(100))

        XCTAssertEqual(outcome, .failed)
    }

    func testStarlinkDishDetectorReturnsReachableCandidate() async {
        let defaultHost = HostConfig.defaultStarlinkDish
        let routerHost = HostConfig(
            displayName: "Starlink",
            address: "192.168.1.1",
            tier: .ispEdge,
            method: .starlink,
            port: 9000,
            interval: .seconds(5),
            timeout: .seconds(2),
            thresholds: LatencyThresholds(degradedMilliseconds: 150, downAfterFailures: 3)
        )
        let detector = StarlinkDishDetector(
            statusClient: SelectiveStarlinkStatusClient(address: routerHost.address, port: routerHost.port),
            hosts: [defaultHost, routerHost]
        )

        let outcome = await detector.detectionOutcome(timeout: .milliseconds(100))

        XCTAssertEqual(outcome, .detected(routerHost))
    }

    func testStarlinkDishDetectorTimesOut() async {
        let detector = StarlinkDishDetector(statusClient: SlowStarlinkStatusClient())

        let outcome = await detector.detectionOutcome(timeout: .milliseconds(10))

        XCTAssertEqual(outcome, .timedOut)
    }

    func testStarlinkDishDetectorTreatsCandidateTimeoutAsInconclusiveNotMissing() async {
        // Each candidate hits ITS OWN deadline long before the outer one, so
        // the outer race never fires. Reporting .notFound here would let the
        // app delete a configured dish merely because the network was slow.
        let detector = StarlinkDishDetector(statusClient: TimedOutStarlinkStatusClient())

        let outcome = await detector.detectionOutcome(timeout: .seconds(5))

        XCTAssertEqual(outcome, .timedOut)
    }

    func testStarlinkDishDetectorPrefersTimeoutOverMissWhenCandidatesDisagree() async {
        // One candidate confirmed absent, another inconclusive: the result
        // must stay inconclusive, because "confirmed miss" is what removes
        // the configured host.
        let quiet = HostConfig(
            displayName: "Dish A",
            address: "192.168.1.10",
            tier: .ispEdge,
            method: .starlink,
            port: 9000
        )
        let slow = HostConfig(
            displayName: "Dish B",
            address: "192.168.1.11",
            tier: .ispEdge,
            method: .starlink,
            port: 9000
        )
        let detector = StarlinkDishDetector(
            statusClient: MixedStarlinkStatusClient(timingOutAddress: slow.address),
            hosts: [quiet, slow]
        )

        let outcome = await detector.detectionOutcome(timeout: .seconds(5))

        XCTAssertEqual(outcome, .timedOut)
    }

    func testStarlinkDishDetectorReportsCancellationSeparatelyFromMiss() async {
        let detector = StarlinkDishDetector(statusClient: SlowStarlinkStatusClient())
        let task = Task {
            await detector.detectionOutcome(timeout: .seconds(60))
        }

        task.cancel()
        let outcome = await task.value

        XCTAssertEqual(outcome, .cancelled)
    }
}

private actor SingleProbeFactory: ProbeFactory {
    private let result: PingResult

    init(result: PingResult) {
        self.result = result
    }

    func makeProbe(for method: PingMethod) async -> any PingProbe {
        SingleProbe(result: result)
    }
}

private struct SingleProbe: PingProbe {
    let result: PingResult

    func measure(_ host: HostConfig) async -> PingResult {
        result.withHostMetadata(from: host)
    }
}

private actor GatewayCancellationTestFactory: ProbeFactory {
    private static let expectedOtherCandidates = DefaultGatewayEndpointResolver.defaultCandidates.count - 1
    private var successReturned = false
    private var successWaiters: [CheckedContinuation<Void, Never>] = []
    private var otherStarted = 0
    private var otherStartWaiters: [CheckedContinuation<Void, Never>] = []
    private var otherCancelled = false
    private var otherCancelWaiters: [CheckedContinuation<Void, Never>] = []
    private var released = false
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func makeProbe(for method: PingMethod) async -> any PingProbe {
        GatewayCancellationTestProbe(factory: self)
    }

    func successDidReturn() {
        successReturned = true
        let waiters = successWaiters
        successWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }

    func otherDidStart() {
        otherStarted += 1
        let waiters = otherStartWaiters
        otherStartWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }

    func otherDidCancel() {
        otherCancelled = true
        let waiters = otherCancelWaiters
        otherCancelWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }

    func waitUntilSuccessReturned(timeout: Duration) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while !successReturned {
            if ContinuousClock.now >= deadline || Task.isCancelled { return false }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return true
    }

    func waitUntilOtherStarted(timeout: Duration) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while otherStarted < Self.expectedOtherCandidates {
            if ContinuousClock.now >= deadline || Task.isCancelled { return false }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return true
    }

    func waitUntilOthersCancelled(timeout: Duration) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while !otherCancelled {
            if ContinuousClock.now >= deadline || Task.isCancelled { return false }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return true
    }

    func waitForRelease() async {
        guard !released else { return }
        await withCheckedContinuation { releaseWaiters.append($0) }
    }

    func releaseOthers() {
        released = true
        let waiters = releaseWaiters
        releaseWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }
}

private struct GatewayCancellationTestProbe: PingProbe {
    let factory: GatewayCancellationTestFactory

    func measure(_ host: HostConfig) async -> PingResult {
        if host.method == .udp, host.port == 53 {
            guard await factory.waitUntilOtherStarted(timeout: .seconds(2)) else {
                return .failure(hostID: host.id, reason: .cancelled).withHostMetadata(from: host)
            }
            await factory.successDidReturn()
            return .success(hostID: host.id, latency: .milliseconds(5)).withHostMetadata(from: host)
        }
        await withTaskCancellationHandler {
            await factory.otherDidStart()
            await factory.waitForRelease()
        } onCancel: {
            Task { await factory.otherDidCancel() }
        }
        return .failure(hostID: host.id, reason: .timeout).withHostMetadata(from: host)
    }
}

private actor CandidateProbeFactory: ProbeFactory {
    let successfulCandidate: DefaultGatewayEndpointResolver.Candidate?
    private(set) var measuredCandidates: [DefaultGatewayEndpointResolver.Candidate] = []

    init(successfulCandidate: DefaultGatewayEndpointResolver.Candidate?) {
        self.successfulCandidate = successfulCandidate
    }

    func makeProbe(for method: PingMethod) async -> any PingProbe {
        CandidateProbe(factory: self)
    }

    func record(_ host: HostConfig) async -> Bool {
        let candidate = DefaultGatewayEndpointResolver.Candidate(method: host.method, port: host.port)
        measuredCandidates.append(candidate)
        guard candidate == successfulCandidate else { return false }
        // Hold the win until every candidate has recorded: the resolver
        // cancels the losers the moment one succeeds, and a loser whose
        // task had not started yet would then skip its measurement
        // entirely, making the full-set assertion flaky under load.
        let expected = DefaultGatewayEndpointResolver.defaultCandidates.count
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while measuredCandidates.count < expected, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
        return true
    }
}

private struct CandidateProbe: PingProbe {
    let factory: CandidateProbeFactory

    func measure(_ host: HostConfig) async -> PingResult {
        if await factory.record(host) {
            return .success(hostID: host.id, latency: .milliseconds(5)).withHostMetadata(from: host)
        }
        return .failure(hostID: host.id, reason: .timeout).withHostMetadata(from: host)
    }
}

private struct UnavailableStarlinkStatusClient: StarlinkStatusFetching {
    func fetchStatus(host: HostConfig) async throws -> StarlinkStatus {
        throw StarlinkStatusFetchError.unavailable
    }
}

private struct InvalidStarlinkStatusClient: StarlinkStatusFetching {
    func fetchStatus(host: HostConfig) async throws -> StarlinkStatus {
        throw StarlinkStatusFetchError.invalidStatus
    }
}

private struct SelectiveStarlinkStatusClient: StarlinkStatusFetching {
    let address: String
    let port: UInt16?

    func fetchStatus(host: HostConfig) async throws -> StarlinkStatus {
        guard host.address == address, host.port == port else {
            throw StarlinkStatusFetchError.unavailable
        }
        return StarlinkStatus(popPingLatencyMilliseconds: 42, telemetry: StarlinkTelemetry(state: "CONNECTED"))
    }
}

private struct SlowStarlinkStatusClient: StarlinkStatusFetching {
    func fetchStatus(host: HostConfig) async throws -> StarlinkStatus {
        try await Task.sleep(for: .seconds(60))
        return StarlinkStatus(popPingLatencyMilliseconds: 42, telemetry: StarlinkTelemetry(state: "CONNECTED"))
    }
}

private struct TimedOutStarlinkStatusClient: StarlinkStatusFetching {
    func fetchStatus(host: HostConfig) async throws -> StarlinkStatus {
        throw StarlinkStatusFetchError.timedOut
    }
}

private struct MixedStarlinkStatusClient: StarlinkStatusFetching {
    let timingOutAddress: String

    func fetchStatus(host: HostConfig) async throws -> StarlinkStatus {
        if host.address == timingOutAddress {
            throw StarlinkStatusFetchError.timedOut
        }
        throw StarlinkStatusFetchError.unavailable
    }
}
