import Foundation

public protocol PingProbe: Sendable {
    func measure(_ host: HostConfig) async -> PingResult
}

public protocol ProbeFactory: Sendable {
    func makeProbe(for method: PingMethod) async -> any PingProbe
}

extension PingResult {
    static func unsupportedMethod(for host: HostConfig) -> PingResult {
        .failure(
            hostID: host.id,
            reason: .unsupportedMethod,
            metadata: ProbeMetadata(note: "Host method is not supported by this version")
        ).withHostMetadata(from: host)
    }
}

public struct HostTester: Sendable {
    private let probeFactory: any ProbeFactory

    public init(probeFactory: any ProbeFactory) {
        self.probeFactory = probeFactory
    }

    public func test(_ host: HostConfig) async -> PingResult {
        guard host.hasSupportedMethod else {
            // Probing a newer build's method with the TCP fallback would
            // fabricate latency/failures for the wrong protocol.
            return .unsupportedMethod(for: host)
        }
        guard host.validationErrors.isEmpty else {
            return .failure(
                hostID: host.id,
                reason: .unknown,
                metadata: ProbeMetadata(note: "Host configuration is invalid")
            ).withHostMetadata(from: host)
        }

        let probe = await probeFactory.makeProbe(for: host.method)
        return await probe.measure(host)
    }
}

public struct DefaultGatewayDetector: Sendable {
    public enum DetectionOutcome: Sendable, Equatable {
        case detected(HostConfig)
        case notFound
        case failed
        case cancelled
    }

    public init() {}

    public func detect() async -> HostConfig? {
        if case let .detected(host) = await detectionOutcome() {
            return host
        }
        return nil
    }

    public func detectionOutcome() async -> DetectionOutcome {
        #if os(macOS)
        do {
            let result = try await AsyncProcess.run(
                executablePath: "/sbin/route",
                arguments: ["-n", "get", "default"],
                timeout: .seconds(3)
            )
            if result.outputWasTruncated { return .failed }
            guard result.terminationStatus == 0,
                  let text = String(data: result.standardOutput, encoding: .utf8),
                  let address = Self.parse(routeOutput: text) else {
                return .notFound
            }
            return .detected(Self.gatewayHost(address: address))
        } catch is CancellationError {
            return .cancelled
        } catch {
            return .failed
        }
        #else
        return .notFound
        #endif
    }

    public static func parse(routeOutput: String) -> String? {
        for line in routeOutput.split(separator: "\n") {
            let parts = line.split(separator: ":", maxSplits: 1).map {
                $0.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if parts.count == 2, parts[0] == "gateway", !parts[1].isEmpty {
                return parts[1]
            }
        }
        return nil
    }

    public static func gatewayHost(address: String) -> HostConfig {
        HostConfig.defaultGatewayHost(address: address)
    }
}

public struct DefaultGatewayEndpointResolver: Sendable {
    public struct Candidate: Equatable, Hashable, Sendable {
        public var method: PingMethod
        public var port: UInt16?

        public init(method: PingMethod, port: UInt16?) {
            self.method = method
            self.port = port
        }
    }

    public static let defaultCandidates: [Candidate] = [
        Candidate(method: .tcp, port: 80),
        Candidate(method: .tcp, port: 443),
        Candidate(method: .https, port: 443),
        Candidate(method: .udp, port: 53)
    ]

    private let probeFactory: any ProbeFactory
    private let candidates: [Candidate]

    public init(
        probeFactory: any ProbeFactory,
        candidates: [Candidate] = Self.defaultCandidates
    ) {
        self.probeFactory = probeFactory
        self.candidates = candidates.isEmpty ? Self.defaultCandidates : candidates
    }

    public func resolve(address: String) async -> HostConfig? {
        let fallback = host(address: address, candidate: candidates[0])
        let resolved = await withTaskGroup(of: HostConfig?.self, returning: HostConfig?.self) { group in
            for candidate in candidates {
                group.addTask {
                    guard !Task.isCancelled else { return nil }
                    let candidateHost = host(address: address, candidate: candidate)
                    let probe = await probeFactory.makeProbe(for: candidate.method)
                    let result = await probe.measure(candidateHost)
                    guard !Task.isCancelled, result.isSuccess else { return nil }
                    return candidateHost
                }
            }

            for await host in group {
                if let host {
                    group.cancelAll()
                    return host
                }
            }
            // Caller cancellation must not masquerade as a successful
            // resolution with the fallback configuration.
            if Task.isCancelled { return nil }
            return fallback
        }
        return Task.isCancelled ? nil : resolved
    }

    private func host(address: String, candidate: Candidate) -> HostConfig {
        var host = DefaultGatewayDetector.gatewayHost(address: address)
        host.method = candidate.method
        host.port = candidate.port
        return host
    }
}

public struct StarlinkDishDetector: Sendable {
    public enum DetectionOutcome: Sendable, Equatable {
        case detected(HostConfig)
        case notFound
        case failed
        case cancelled
        /// The race timed out before any candidate answered. Distinct from
        /// `.notFound`: callers must not treat a slow dish as a missing one
        /// (the app model removes "missing" Starlink hosts on .notFound).
        case timedOut
    }

    private enum DetectionResult: Sendable {
        case detected(HostConfig)
        case miss
        /// A candidate hit its own per-request timeout. Inconclusive: with no
        /// success and at least one timeout we cannot tell "no dish" from
        /// "slow network", so the outcome must not read as a confirmed miss.
        case timedOut
        case failed
        case cancelled
    }

    private let statusClient: any StarlinkStatusFetching
    private let hosts: [HostConfig]

    public init(
        statusClient: any StarlinkStatusFetching = StarlinkStatusGRPCClient(transport: StarlinkHTTP2Transport()),
        hosts: [HostConfig] = HostConfig.starlinkDiscoveryCandidates
    ) {
        self.statusClient = statusClient
        self.hosts = Array(hosts.prefix(8))
    }

    public func detectionOutcome(timeout: Duration = .seconds(2)) async -> DetectionOutcome {
        let outcome = await TimeoutRace.run(timeout, joinTimeout: .milliseconds(500)) {
            await self.detectCandidateOutcome()
        }
        switch outcome {
        case let .success(outcome):
            return outcome
        case .timeout:
            return .timedOut
        case .cancelled:
            return .cancelled
        case .failure:
            return .failed
        }
    }

    private func detectCandidateOutcome() async -> DetectionOutcome {
        await withTaskGroup(of: DetectionResult.self, returning: DetectionOutcome.self) { group in
            let statusClient = statusClient
            for host in hosts {
                group.addTask {
                    guard !Task.isCancelled else { return .cancelled }
                    do {
                        _ = try await statusClient.fetchStatus(host: host)
                        return .detected(host)
                    } catch is CancellationError {
                        return .cancelled
                    } catch StarlinkStatusFetchError.unavailable {
                        return .miss
                    } catch StarlinkStatusFetchError.timedOut {
                        return .timedOut
                    } catch {
                        return .failed
                    }
                }
            }

            var pendingCandidates = hosts.count
            var sawFailure = false
            var sawTimeout = false
            while let result = await group.next() {
                switch result {
                case .detected(let detected):
                    group.cancelAll()
                    return .detected(detected)
                case .cancelled:
                    group.cancelAll()
                    return .cancelled
                case .failed:
                    sawFailure = true
                    pendingCandidates -= 1
                case .timedOut:
                    // A candidate's own deadline can fire before the outer
                    // one: that is "inconclusive", not "confirmed miss" —
                    // reporting .notFound here would let the app delete a
                    // configured dish because the network was slow.
                    sawTimeout = true
                    pendingCandidates -= 1
                case .miss:
                    pendingCandidates -= 1
                }
                if pendingCandidates == 0 {
                    group.cancelAll()
                    if sawFailure { return .failed }
                    return sawTimeout ? .timedOut : .notFound
                }
            }
            return sawTimeout ? .timedOut : .failed
        }
    }
}

public actor HostStore {
    private var orderedHosts: [HostConfig]
    private var primaryID: UUID?
    /// True only when the primary was explicitly chosen by the user (via
    /// `selectPrimaryHost` or a persisted choice that differs from the
    /// automatic preference). Automatic fallbacks re-evaluate when hosts change.
    private var primaryIsExplicit = false

    public init(
        defaultHosts: [HostConfig] = HostConfig.defaultHosts(),
        primaryHostID: UUID? = nil,
        primaryIsExplicit: Bool? = nil
    ) {
        let normalized = Self.coalescingManagedDefaultGatewayHosts(
            defaultHosts,
            primaryID: primaryHostID ?? HostConfig.preferredPrimary(in: defaultHosts)?.id
        )
        self.orderedHosts = normalized.hosts
        let preferredID = HostConfig.preferredPrimary(in: normalized.hosts)?.id
        let resolvedID = normalized.primaryID.flatMap { candidate in
            normalized.hosts.contains { $0.id == candidate } ? candidate : nil
        } ?? preferredID
        self.primaryID = resolvedID
        // Only legacy snapshots lack an explicit selection marker.
        self.primaryIsExplicit = resolvedID != nil && resolvedID == primaryHostID
            && (primaryIsExplicit ?? (resolvedID != preferredID))
    }

    fileprivate func configuration() -> (hosts: [HostConfig], primaryID: UUID?, primaryIsExplicit: Bool) {
        (orderedHosts, primaryHostID(), primaryIsExplicit)
    }

    public func hosts() -> [HostConfig] {
        orderedHosts
    }

    public func enabledHosts() -> [HostConfig] {
        orderedHosts.filter(\.isEnabled)
    }

    public func primaryHostID() -> UUID? {
        primaryID ?? HostConfig.preferredPrimary(in: orderedHosts)?.id
    }

    public func primaryHost() -> HostConfig? {
        orderedHosts.first { $0.id == primaryID } ?? HostConfig.preferredPrimary(in: orderedHosts)
    }

    public func upsert(_ host: HostConfig) {
        let hadInternetHost = orderedHosts.contains {
            $0.isEnabled && $0.hasSupportedMethod && !$0.measuresOnlyLocalNetwork
        }
        if let index = orderedHosts.firstIndex(where: { $0.id == host.id }) {
            orderedHosts[index] = host
        } else if let index = orderedHosts.firstIndex(where: { Self.isManagedDefaultGateway($0) && Self.isManagedDefaultGateway(host) }) {
            let replacedID = orderedHosts[index].id
            orderedHosts[index] = host
            if primaryID == replacedID {
                primaryID = host.id
            }
        } else {
            orderedHosts.append(host)
        }
        let currentPrimary = orderedHosts.first { $0.id == primaryID }
        let primaryIsLocalOnly = currentPrimary?.measuresOnlyLocalNetwork ?? false
        let primaryIsUnsupported = currentPrimary.map { !$0.hasSupportedMethod } ?? false
        if primaryID == nil
            || (!primaryIsExplicit && (
                (primaryIsLocalOnly && !hadInternetHost && host.isEnabled && !host.measuresOnlyLocalNetwork)
                    || primaryIsUnsupported
            )) {
            // Automatic fallback follows the best measurable host: a
            // local-only or unsupported-method primary yields when a usable
            // host is added, unless the user explicitly chose it.
            primaryID = HostConfig.preferredPrimary(in: orderedHosts)?.id
        }
        coalesceManagedDefaultGatewayHosts()
    }

    public func delete(_ id: UUID) {
        orderedHosts.removeAll { $0.id == id }
        if primaryID == id {
            primaryID = HostConfig.preferredPrimary(in: orderedHosts)?.id
            primaryIsExplicit = false
        }
    }

    public func selectPrimaryHost(_ id: UUID) {
        guard orderedHosts.contains(where: { $0.id == id }) else { return }
        primaryID = id
        primaryIsExplicit = true
    }

    public func reset(defaultHosts: [HostConfig] = HostConfig.defaultHosts()) {
        orderedHosts = defaultHosts
        primaryID = HostConfig.preferredPrimary(in: defaultHosts)?.id
        primaryIsExplicit = false
        coalesceManagedDefaultGatewayHosts()
    }

    public func reconcile(hosts: [HostConfig], primaryHostID: UUID?) {
        let previousPrimaryID = primaryID
        let requestedPrimaryID = primaryHostID ?? primaryID
        let normalized = Self.coalescingManagedDefaultGatewayHosts(
            hosts,
            primaryID: requestedPrimaryID
        )
        orderedHosts = normalized.hosts
        let preferredID = HostConfig.preferredPrimary(in: orderedHosts)?.id
        let resolvedID = normalized.primaryID.flatMap { candidate in
            orderedHosts.contains { $0.id == candidate } ? candidate : nil
        } ?? preferredID
        primaryID = resolvedID
        if primaryHostID != nil {
            // Keep explicit intent when reconciliation preserves the same
            // primary the user already selected (even if it matches the
            // automatic preference). A restored/synced primary that differs
            // from both the previous and automatic preference is explicit;
            // a stale echo of the automatic primary stays automatic.
            let keptExplicitSelection = primaryIsExplicit
                && resolvedID != nil
                && resolvedID == previousPrimaryID
            let importedDifferentPrimary = primaryHostID != previousPrimaryID
                && resolvedID != nil
                && resolvedID != preferredID
            primaryIsExplicit = keptExplicitSelection || importedDifferentPrimary
        } else {
            primaryIsExplicit = primaryIsExplicit && resolvedID != nil && resolvedID == previousPrimaryID
        }
    }

    private static func isManagedDefaultGateway(_ host: HostConfig) -> Bool {
        host.isManagedDefaultGateway
    }

    private func coalesceManagedDefaultGatewayHosts() {
        let normalized = Self.coalescingManagedDefaultGatewayHosts(orderedHosts, primaryID: primaryID)
        orderedHosts = normalized.hosts
        primaryID = normalized.primaryID
    }

    private static func coalescingManagedDefaultGatewayHosts(
        _ hosts: [HostConfig],
        primaryID: UUID?
    ) -> (hosts: [HostConfig], primaryID: UUID?) {
        guard let keptGatewayIndex = hosts.firstIndex(where: Self.isManagedDefaultGateway) else {
            return (hosts, primaryID)
        }
        let keptGatewayID = hosts[keptGatewayIndex].id
        var removedPrimary = false
        var seenGateway = false
        let normalizedHosts = hosts.filter { host in
            guard Self.isManagedDefaultGateway(host) else { return true }
            if !seenGateway {
                seenGateway = true
                return true
            }
            if primaryID == host.id {
                removedPrimary = true
            }
            return false
        }
        return (normalizedHosts, removedPrimary ? keptGatewayID : primaryID)
    }
}

public actor MeasurementScheduler {
    private let probeFactory: any ProbeFactory
    private let logger: (@Sendable (String) -> Void)?
    private let probePermits: AsyncPermitPool
    private let sleepUntil: @Sendable (Duration, Duration) async throws -> Void
    private var cadenceInputs: CadenceInputs = .default
    private var tasks: [BoundedTaskLifetime] = []
    private var shutdownTask: Task<Void, Never>?
    private var shutdownToken: UUID?
    /// Runtime lifecycle generation ordering for start/stop calls; protects
    /// against Swift actor reentrancy running a stale restart after a newer pause.
    private var latestRuntimeGeneration: UInt?
    private var continuation: AsyncStream<PingResult>.Continuation?
    private var generation = 0
    private var lastFailureLogByHost: [UUID: (reason: FailureReason, date: Date)] = [:]

    public init(
        probeFactory: any ProbeFactory,
        logger: (@Sendable (String) -> Void)? = nil,
        maxConcurrentProbes: Int = 8
    ) {
        let clock = ContinuousClock()
        self.probeFactory = probeFactory
        self.logger = logger
        self.probePermits = AsyncPermitPool(permits: max(1, maxConcurrentProbes))
        self.sleepUntil = { duration, tolerance in
            try await clock.sleep(until: clock.now.advanced(by: duration), tolerance: tolerance)
        }
    }

    public init<C: Clock>(
        probeFactory: any ProbeFactory,
        logger: (@Sendable (String) -> Void)? = nil,
        maxConcurrentProbes: Int = 8,
        clock: C
    ) where C.Duration == Duration {
        self.probeFactory = probeFactory
        self.logger = logger
        self.probePermits = AsyncPermitPool(permits: max(1, maxConcurrentProbes))
        self.sleepUntil = { duration, tolerance in
            try await clock.sleep(until: clock.now.advanced(by: duration), tolerance: tolerance)
        }
    }

    /// Updates the environment inputs that scale probe cadence. Applied on each
    /// host's next loop iteration; a live scheduler picks it up without restart.
    public func setCadenceInputs(_ inputs: CadenceInputs) {
        cadenceInputs = inputs
    }

    public func start(
        hosts: [HostConfig],
        allowsLocalNetworkProbes: Bool = true,
        runtimeGeneration: UInt? = nil
    ) async -> AsyncStream<PingResult> {
        if let runtimeGeneration {
            if let latest = latestRuntimeGeneration, runtimeGeneration < latest {
                return AsyncStream { $0.finish() }
            }
            latestRuntimeGeneration = runtimeGeneration
        }
        if !tasks.isEmpty {
            logger?("scheduler restart generation=\(generation) cancelingTasks=\(tasks.count)")
        }
        generation += 1
        let runGeneration = generation
        continuation?.finish()
        continuation = nil
        await stopTasks()
        guard runGeneration == generation else {
            return AsyncStream { $0.finish() }
        }
        lastFailureLogByHost.removeAll()

        // Deep but bounded: multiple hosts probe concurrently and the runtime
        // consumes results serially, so `bufferingNewest(1)` silently dropped
        // results (skewing loss statistics and delaying down-transition
        // detection). Fully unbounded is the other failure mode -- a consumer
        // stalled on slow history writes would accumulate results without limit
        // over a long unattended session. 1024 absorbs any realistic burst.
        let stream = AsyncStream<PingResult>(bufferingPolicy: .bufferingNewest(1024)) { streamContinuation in
            self.continuation = streamContinuation
            streamContinuation.onTermination = { [weak self] _ in
                Task { await self?.logResultStreamTermination(generation: runGeneration) }
            }
        }

        var measurableHosts: [HostConfig] = []
        var disabledCount = 0
        var unsupportedCount = 0
        var localSuppressedCount = 0
        var invalidHostIDs: [String] = []
        // Sanitize like HostTester: an unvalidated zero/negative interval
        // would otherwise busy-loop the scheduler; count and log invalid
        // hosts instead of dropping them silently.
        var sanitizedHosts: [HostConfig] = []
        for host in hosts {
            if let sanitized = host.sanitizedForStorage() {
                sanitizedHosts.append(sanitized)
            } else {
                invalidHostIDs.append(host.id.uuidString)
            }
        }
        for host in sanitizedHosts {
            if !host.isEnabled {
                disabledCount += 1
            } else if !host.hasSupportedMethod {
                unsupportedCount += 1
            } else if !allowsLocalNetworkProbes, host.requiresLocalNetworkPermission {
                localSuppressedCount += 1
            } else {
                measurableHosts.append(host)
            }
        }
        let invalidSuffix = invalidHostIDs.isEmpty
            ? ""
            : " invalidIDs=\(invalidHostIDs.joined(separator: ","))"
        logger?("scheduler start generation=\(runGeneration) hosts=\(hosts.count) measurable=\(measurableHosts.count) disabled=\(disabledCount) unsupported=\(unsupportedCount) invalid=\(invalidHostIDs.count) localSuppressed=\(localSuppressedCount) allowsLocal=\(allowsLocalNetworkProbes)\(invalidSuffix)")

        for host in measurableHosts {
            let task = BoundedTaskLifetime { [weak self] in
                guard !Task.isCancelled else { return }
                await self?.runLoop(for: host, generation: runGeneration)
            }
            tasks.append(task)
        }

        return stream
    }

    public func stop(runtimeGeneration: UInt? = nil) async {
        if let runtimeGeneration {
            if let latest = latestRuntimeGeneration, runtimeGeneration < latest {
                return
            }
            latestRuntimeGeneration = runtimeGeneration
        }
        generation += 1
        let stopGeneration = generation
        await stopTasks()
        // A start() superseding this stop during stopTasks() owns the new
        // continuation; the stale stop must not finish/clear it.
        guard stopGeneration == generation else { return }
        continuation?.finish()
        continuation = nil
    }

    private func logResultStreamTermination(generation terminatedGeneration: Int) {
        logger?("scheduler result stream terminated generation=\(terminatedGeneration) currentGeneration=\(generation)")
    }

    private func stopTasks() async {
        let runningTasks = tasks
        tasks.removeAll()
        runningTasks.forEach { $0.task.cancel() }

        guard !runningTasks.isEmpty || shutdownTask != nil else { return }
        let priorShutdown = shutdownTask
        let token = UUID()
        let log = logger
        let shutdown = Task {
            await priorShutdown?.value
            // A probe that ignores cancellation must not wedge stop/restart
            // (and, via PingRuntime.stop, app termination) forever.
            await BoundedTaskLifetime.cancelAndJoin(runningTasks, within: .seconds(5), log: { message in
                log?("scheduler \(message)")
            })
        }
        shutdownTask = shutdown
        shutdownToken = token
        await shutdown.value
        if shutdownToken == token {
            shutdownTask = nil
            shutdownToken = nil
        }
    }

    private nonisolated func runLoop(for host: HostConfig, generation: Int) async {
        logger?("scheduler runLoop begin generation=\(generation) hostID=\(host.id.uuidString) method=\(host.method.rawValue)")
        // Scheduler cannot consume PingRuntime's downstream health without reversing the result-stream dependency, so cadence derives the same transition locally.
        var cadenceHealth = HostHealth(hostID: host.id, thresholds: host.thresholds)
        var idleBackoff = ProbeIdleBackoffTracker()
        while !Task.isCancelled {
            let probe = await probeFactory.makeProbe(for: host.method)
            do {
                try await probePermits.acquire()
            } catch {
                return
            }
            guard !Task.isCancelled else {
                await probePermits.release()
                return
            }
            let permitLease = AsyncPermitLease(pool: probePermits)
            // The permit remains leased for the complete measurement lifetime.
            // Stop/restart joins with a bounded grace (see stopTasks), so a
            // non-cooperative probe can briefly overlap its successor; the
            // generation guard prevents stale results from publishing.
            let result = await probe.measure(host)
            await permitLease.release()
            guard !Task.isCancelled, await publish(result, for: host, generation: generation) else { return }
            let previousStatus = cadenceHealth.status
            cadenceHealth.ingest(result)
            let nextInterval = idleBackoff.interval(
                after: result,
                previousStatus: previousStatus,
                currentStatus: cadenceHealth.status,
                baseInterval: host.interval
            )
            let effectiveInterval = await currentEffectiveInterval(base: nextInterval)
            do {
                // Tolerance lets the OS coalesce timer fires across hosts so the
                // CPU/radio can settle between bursts instead of waking per-host.
                let tolerance = Duration.seconds(min(max(effectiveInterval.seconds * 0.25, 1), 30))
                try await sleepUntil(effectiveInterval, tolerance)
            } catch {
                break
            }
        }
        logger?("scheduler runLoop end generation=\(generation) hostID=\(host.id.uuidString)")
    }

    private func currentEffectiveInterval(base: Duration) -> Duration {
        cadenceInputs.effectiveInterval(base: base)
    }

    private func publish(_ result: PingResult, for host: HostConfig, generation: Int) -> Bool {
        guard generation == self.generation else { return false }
        if shouldLogFailure(result) {
            logger?("scheduler result hostID=\(host.id.uuidString) failure=\(String(describing: result.failureReason))")
        }
        continuation?.yield(result)
        return true
    }

    private func shouldLogFailure(_ result: PingResult) -> Bool {
        guard let failureReason = result.failureReason else {
            lastFailureLogByHost.removeValue(forKey: result.hostID)
            return false
        }
        let last = lastFailureLogByHost[result.hostID]
        if last?.reason == failureReason,
           let lastDate = last?.date,
           result.timestamp.timeIntervalSince(lastDate) < 60 {
            return false
        }
        lastFailureLogByHost[result.hostID] = (failureReason, result.timestamp)
        return true
    }
}

enum RuntimeLifecycleTestEvent: Equatable, Sendable {
    case resetStarted
    case resetCoalesced
    case deferredRestart
    case deferredStop
    case deferredPause
    case fullStopClaimed
    case stopSupersededFlushStarted
    case stopSupersededFlushWaiting
    case stopFlushStarted
    case snapshotStreamFinished
}

public actor PingRuntime {
    public let hostStore: HostStore
    private let scheduler: MeasurementScheduler
    private let historyStore: (any PingHistoryStore)?
    private let historyWriter: HistoryWriteBuffer?
    private var allowsLocalNetworkProbes: Bool
    private var networkChangeDeliveryID: UUID?
    private var alertEngine: AlertDecisionEngine
    private let networkDiagnoser = NetworkPerspectiveDiagnoser()
    private var healthByHost: [UUID: HostHealth] = [:]
    private var samplesByHost: [UUID: SampleSeries] = [:]
    private var streamTask: Task<Void, Never>?
    /// Consumers handed off by a lifecycle op but not joined yet. Held in
    /// actor state, not in the op's locals: a later op that finds
    /// `streamTask` already nil must still wait for them, or it installs a
    /// consumer that ingests alongside a retiring one and the two evaluate
    /// alert transitions out of order.
    private var retiringConsumers: [RetiringConsumer] = []
    /// True while `reset()` is clearing history/state: measurement starts
    /// are deferred so no consumer can write into a history being deleted.
    private var isDestructiveReset = false
    /// The single in-flight destructive reset operation; overlapping reset()
    /// calls coalesce into this operation instead of racing its steps.
    private var activeResetTask: Task<Void, Never>?
    /// What lifecycle op occurred while `isDestructiveReset` was set; nil
    /// means none and the reset's own restart applies (monitoring resumes,
    /// as before). Kept distinct so a pause (stopMeasurements, e.g. system
    /// sleep) is not escalated into a full stop() that finishes the snapshot
    /// and alert streams.
    private enum DeferredMeasurementRequest {
        case restart
        case stop
        case stopMeasurements
    }
    private var measurementRequestDuringReset: DeferredMeasurementRequest?

    /// Box so one retiring consumer can be joined by several lifecycle ops
    /// and dropped only once its task has actually completed.
    private final class RetiringConsumer {
        let task: Task<Void, Never>
        var hasCompleted = false
        init(_ task: Task<Void, Never>) { self.task = task }
    }
    /// Bumped by every lifecycle operation (start/restart/stop/stopMeasurements).
    /// A lifecycle op that observes a different generation after an await was
    /// superseded and must not mutate shared session state (streamTask,
    /// continuation, alert-delivery).
    private var lifecycleGeneration: UInt = 0
    /// Token for the most recent full stop. A measurement-only pause bumps
    /// `lifecycleGeneration` but not this intent, so it cannot cancel a full
    /// stop's stream teardown; a restart clears it and still supersedes stop.
    private var nextFullStopToken: UInt = 0
    private var pendingFullStopToken: UInt?
    private var continuation: AsyncStream<RuntimeSnapshot>.Continuation?
    private var continuationToken: UUID?
    private var alertContinuationToken: UUID?
    private var alertWaiter: CheckedContinuation<RuntimeAlertEvent?, Never>?
    private var alertDeliveryFinished = false
    private var pendingAlertEvents = RuntimeAlertEventBuffer(capacity: 256)
    /// Publication order for freshness checks; this is not a delivery receipt.
    public private(set) var latestAlertSequence: UInt64 = 0
    private var cachedHosts: [HostConfig] = []
    private var hostByID: [UUID: HostConfig] = [:]
    private var cachedPrimaryHostID: UUID?
    private var cachedPrimaryIsExplicit = false
    private var broadOutageCoordinator = BroadOutageAlertCoordinator()
    private var lifecycleTestEventHandler: (@Sendable (RuntimeLifecycleTestEvent) -> Void)?

    func setLifecycleTestEventHandlerForTesting(
        _ handler: (@Sendable (RuntimeLifecycleTestEvent) -> Void)?
    ) {
        lifecycleTestEventHandler = handler
    }

    private func emitLifecycleTestEvent(_ event: RuntimeLifecycleTestEvent) {
        lifecycleTestEventHandler?(event)
    }

    public init(
        hostStore: HostStore = HostStore(),
        scheduler: MeasurementScheduler,
        historyStore: (any PingHistoryStore)? = nil,
        allowsLocalNetworkProbes: Bool = true,
        notificationRules: NotificationRuleSet = NotificationRuleSet(),
        alertClock: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now },
        logger: (@Sendable (String) -> Void)? = nil
    ) {
        self.hostStore = hostStore
        self.scheduler = scheduler
        self.historyStore = historyStore
        self.historyWriter = historyStore.map { HistoryWriteBuffer(store: $0, logger: logger) }
        self.allowsLocalNetworkProbes = allowsLocalNetworkProbes
        self.alertEngine = AlertDecisionEngine(rules: notificationRules, monotonicNow: alertClock)
    }

    /// Latest-state stream. Deliberately conflating (`bufferingNewest(1)`): a slow
    /// consumer should skip to the newest state, not replay stale intermediates.
    /// One-shot events must never ride this stream -- use ``alerts()``.
    public func snapshots() async -> AsyncStream<RuntimeSnapshot> {
        await refreshHostCache()
        let token = UUID()
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            // Finish a superseded subscriber's stream so its `for await` loop
            // ends instead of hanging on an orphaned continuation forever.
            self.continuation?.finish()
            self.continuation = continuation
            self.continuationToken = token
            continuation.onTermination = { [weak self] _ in
                Task { await self?.clearContinuation(token: token) }
            }
            self.publishSnapshot()
        }
    }

    /// Returns the fully refreshed runtime state without replacing the live
    /// snapshot-stream subscriber. Host mutation commit queues use this as the
    /// publication handoff after an awaited runtime mutation completes.
    public func currentSnapshot() async -> RuntimeSnapshot {
        await refreshHostCache()
        return makeSnapshot()
    }

    /// One-shot alert events. Delivery is demand-driven so a stalled subscriber
    /// cannot create an unbounded `AsyncStream` buffer. The actor-owned queue has
    /// a finite capacity and coalesces only undelivered transition cycles: a
    /// down/recovery pair is omitted together, never as a single orphaned edge.
    public func alerts() -> AsyncStream<RuntimeAlertEvent> {
        let token = UUID()
        alertWaiter?.resume(returning: nil)
        alertWaiter = nil
        alertContinuationToken = token
        alertDeliveryFinished = false
        return AsyncStream(unfolding: { [weak self] in
            guard let self else { return nil }
            return await self.nextAlertEvent(token: token)
        }, onCancel: { [weak self] in
            Task { await self?.cancelAlertDelivery(token: token) }
        })
    }

    private func nextAlertEvent(token: UUID) async -> RuntimeAlertEvent? {
        guard alertContinuationToken == token else { return nil }
        if let event = pendingAlertEvents.popFirst() {
            return event
        }
        guard !alertDeliveryFinished else { return nil }

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard alertContinuationToken == token, !Task.isCancelled else {
                    continuation.resume(returning: nil)
                    return
                }
                alertWaiter = continuation
            }
        } onCancel: {
            Task { await self.cancelAlertDelivery(token: token) }
        }
    }

    public func start() async {
        await restartScheduler()
    }

    /// Moves the active consumer into the retiring set. Synchronous on
    /// purpose: there is no await between clearing `streamTask` and
    /// recording it, so a concurrent lifecycle op always finds it in one
    /// place or the other, never in neither.
    private func handOffActiveConsumer() {
        guard let current = streamTask else { return }
        streamTask = nil
        current.cancel()
        retiringConsumers.append(RetiringConsumer(current))
    }

    /// Waits for every consumer retired so far, including ones another op
    /// handed off (and may itself be awaiting). An entry is removed only
    /// after its task completed, so returning means no ingest is in flight.
    private func joinRetiringConsumers() async {
        while let pending = retiringConsumers.first(where: { !$0.hasCompleted }) {
            await pending.task.value
            pending.hasCompleted = true
            retiringConsumers.removeAll { $0 === pending }
        }
    }

    public func restartScheduler(refreshCache: Bool = true) async {
        lifecycleGeneration &+= 1
        let generation = lifecycleGeneration
        pendingFullStopToken = nil
        if isDestructiveReset {
            // reset() owns measurement startup until its destructive phase
            // finishes; record the request so its final step can apply it.
            recordDeferredRequest(.restart)
            return
        }
        handOffActiveConsumer()
        if refreshCache {
            await refreshHostCache()
            guard generation == lifecycleGeneration else { return }
        }
        let resultStream = await scheduler.start(
            hosts: cachedHosts.filter(\.isEnabled),
            allowsLocalNetworkProbes: allowsLocalNetworkProbes,
            runtimeGeneration: generation
        )
        // Join every retiring consumer — ours and any a concurrent op handed
        // off — before installing the new one: its stream still delivers
        // buffered results after finish(), and concurrent ingests would
        // evaluate transitions out of order.
        await joinRetiringConsumers()
        guard generation == lifecycleGeneration else {
            // Superseded while starting: the newer lifecycle op owns the
            // scheduler now; drop our stream rather than installing a
            // second consumer alongside it.
            return
        }
        streamTask = Task { [weak self] in
            for await result in resultStream {
                await self?.ingestScheduled(result, lifecycleGeneration: generation)
            }
        }
        publishSnapshot()
    }

    public func stop() async {
        lifecycleGeneration &+= 1
        let generation = lifecycleGeneration
        if isDestructiveReset {
            recordDeferredRequest(.stop)
            // A full stop must not return before it is actually complete:
            // wait for the in-flight reset to apply the deferred stop.
            if let activeResetTask {
                await activeResetTask.value
            }
            return
        }
        nextFullStopToken &+= 1
        let stopToken = nextFullStopToken
        pendingFullStopToken = stopToken
        emitLifecycleTestEvent(.fullStopClaimed)
        await stopMeasurementSession(generation: generation)
        guard pendingFullStopToken == stopToken else {
            // Superseded by a restart/replacement stop: that op owns the
            // continuation and alert-delivery state; do not finish here. A
            // caller awaiting this stop still must not return while history
            // it observed is pending, so flush before returning.
            emitLifecycleTestEvent(.stopSupersededFlushStarted)
            await historyWriter?.flushNow { [weak self] in
                Task { [weak self] in
                    await self?.emitLifecycleTestEvent(.stopSupersededFlushWaiting)
                }
            }
            return
        }
        emitLifecycleTestEvent(.stopFlushStarted)
        // Deliberately do not clear pendingAlertEvents here: subscribers
        // drain buffered alerts after stop() (finished stream semantics).
        // reset() is the explicit-state-clearing operation.
        await historyWriter?.flushNow()
        // The flush suspends: a restart that lands during it clears the stop
        // intent and owns the continuation; a measurement pause must not.
        guard pendingFullStopToken == stopToken else { return }
        pendingFullStopToken = nil
        continuation?.finish()
        emitLifecycleTestEvent(.snapshotStreamFinished)
        continuation = nil
        continuationToken = nil
        alertDeliveryFinished = true
        alertWaiter?.resume(returning: nil)
        alertWaiter = nil
    }

    public func stopMeasurements() async {
        lifecycleGeneration &+= 1
        let generation = lifecycleGeneration
        if isDestructiveReset {
            recordDeferredRequest(.stopMeasurements)
            if let activeResetTask {
                await activeResetTask.value
            }
            return
        }
        await stopMeasurementSession(generation: generation)
        guard generation == lifecycleGeneration else { return }
        publishSnapshot()
    }

    /// Records a lifecycle op requested while reset() owns the destructive
    /// phase. A later measurement pause never weakens an already-deferred
    /// full stop; a restart still supersedes either.
    private func recordDeferredRequest(_ request: DeferredMeasurementRequest) {
        switch request {
        case .stop:
            measurementRequestDuringReset = .stop
            emitLifecycleTestEvent(.deferredStop)
        case .stopMeasurements:
            if measurementRequestDuringReset != .stop {
                measurementRequestDuringReset = .stopMeasurements
            }
            emitLifecycleTestEvent(.deferredPause)
        case .restart:
            measurementRequestDuringReset = .restart
            emitLifecycleTestEvent(.deferredRestart)
        }
    }

    /// Retires the active consumer and stops the scheduler, then waits for
    /// every consumer retired so far to finish ingesting before returning.
    private func stopMeasurementSession(generation: UInt) async {
        // Hand off rather than capture: a restart that starts while we are
        // suspended must join this consumer too, not install alongside it.
        handOffActiveConsumer()
        await scheduler.stop(runtimeGeneration: generation)
        await joinRetiringConsumers()
    }

    /// Ingest for results delivered by the active scheduler consumer. Old
    /// consumers are joined before a replacement is installed and each host's
    /// probes are sequential, so arrival order IS completion order; a backward
    /// wall-clock step that makes a newer completion's timestamp earlier than
    /// the previous one must not discard it as stale.
    func ingestScheduled(_ result: PingResult) async {
        await ingest(result, measurementGeneration: lifecycleGeneration)
    }

    /// Consumer-tagged scheduled result ingest: a result delivered after a
    /// newer lifecycle generation retired its consumer must not change
    /// health, samples, history, or alerts.
    func ingestScheduled(_ result: PingResult, lifecycleGeneration expectedGeneration: UInt) async {
        await ingest(result, measurementGeneration: expectedGeneration)
    }

    public func ingest(_ result: PingResult) async {
        await ingest(result, measurementGeneration: nil)
    }

    private func ingest(_ result: PingResult, measurementGeneration: UInt?) async {
        if cachedHosts.isEmpty {
            await refreshHostCache()
        }
        let host = hostByID[result.hostID]
        if let measurementGeneration {
            // Check after the cache refresh. The scheduler may have retired
            // this consumer while the runtime was suspended.
            guard measurementGeneration == lifecycleGeneration else { return }
            // Scheduler-delivered results carry the probed host metadata. If
            // the host endpoint changed or was removed while this result sat
            // buffered, drop it before touching health, samples, history, or
            // alerts: it belongs to a retired endpoint generation.
            guard let host,
                  result.address == host.address,
                  result.method == host.method,
                  result.port == host.port,
                  result.preservedForeignMethodRawValue == host.preservedForeignMethodRawValue else {
                return
            }
        }
        var health = healthByHost[result.hostID] ?? HostHealth(hostID: result.hostID, thresholds: host?.thresholds ?? .defaults)
        // Stale result (direct/out-of-order ingest of a buffered result):
        // keep it in history, but never let it regress health, replace the
        // live anchor, or evaluate transitions out of order. Scheduler
        // deliveries arrive in completion order and skip this wall-clock
        // comparison entirely.
        if measurementGeneration == nil,
           let latestTimestamp = health.latestResult?.timestamp,
           result.timestamp < latestTimestamp {
            // An anchor recorded before a backwards clock step sits in our
            // future, so EVERY result after the step looks older by
            // construction. That is a clock correction, not out-of-order
            // delivery: re-anchor immediately instead of discarding until the
            // first `downAfterFailures` probes of a real outage are swallowed.
            guard latestTimestamp > Date() else {
                await historyWriter?.append(result)
                return
            }
        }
        let previousStatus = health.status
        health.ingest(result)
        healthByHost[result.hostID] = health

        samplesByHost[result.hostID, default: SampleSeries(hostID: result.hostID)].append(result)
        await historyWriter?.append(result)

        if host != nil, host?.notifications != .muted {
            var alerts: [AlertDecision] = []
            let aggregateAlert: AlertDecision?
            switch broadOutageCoordinator.aggregateCandidate(
                hosts: cachedHosts,
                healthByHost: healthByHost,
                rules: alertEngine.rules
            ) {
            case let .internetLoss(latestResults):
                aggregateAlert = alertEngine.evaluateInternetLoss(results: latestResults, at: result.timestamp)
            case .pathRecovered:
                aggregateAlert = .pathRecovered
            case nil:
                aggregateAlert = nil
            }
            // Commit the diagnosis engine's cooldown/signature state only once we
            // know the alert will actually be delivered; otherwise a suppressed
            // (all-muted) diagnosis would burn the cooldown of a later real one.
            let diagnosis = networkDiagnoser.diagnose(hosts: cachedHosts, healthByHost: healthByHost)
            var diagnosisAlert: AlertDecision?
            if let aggregateAlert {
                alerts.append(aggregateAlert)
                broadOutageCoordinator.recordDelivered(aggregateAlert, hosts: cachedHosts, healthByHost: healthByHost)
            } else if diagnosis.verdict == .allReachable,
                      let recoveredAlert = broadOutageCoordinator.pathRecoveredAlertIfNeeded(rules: alertEngine.rules) {
                alerts.append(recoveredAlert)
            } else if !broadOutageCoordinator.isPathAlertActive,
                      let candidate = alertEngine.diagnosisAlertCandidate(diagnosis, at: result.timestamp),
                      !shouldSuppressDiagnosisAlert(candidate.decision) {
                alertEngine.commit(candidate)
                diagnosisAlert = candidate.decision
                broadOutageCoordinator.recordDelivered(candidate.decision, hosts: cachedHosts, healthByHost: healthByHost)
            }
            // Always evaluate the per-host transition so edge detection and the
            // high-latency streak counters are never perturbed by unrelated
            // diagnosis activity. Broader network alerts own the user-visible
            // outage/recovery edge, so redundant host transitions are elided.
            let transitionCandidate = alertEngine.transitionAlertCandidate(
                result: result,
                previousStatus: previousStatus,
                currentStatus: health.status
            )
            if let diagnosisAlert {
                alerts.append(diagnosisAlert)
            }
            if let transitionCandidate {
                let isRecoveryCandidate: Bool
                if case .recovered = transitionCandidate.decision {
                    isRecoveryCandidate = true
                } else {
                    isRecoveryCandidate = false
                }
                // A down-to-up transition can still produce a non-recovery
                // candidate (e.g. a slow first success delivering
                // `.highLatency` when recovery alerts are disabled). Clear
                // the observed recovery's suppression ID regardless of which
                // candidate won, or a later genuine recovery is swallowed.
                if previousStatus == .down, health.status != .down, !isRecoveryCandidate {
                    _ = broadOutageCoordinator.shouldSuppressTransition(
                        .recovered(hostID: result.hostID),
                        diagnosisAlert: diagnosisAlert,
                        aggregateAlert: aggregateAlert
                    )
                }
                if broadOutageCoordinator.shouldSuppressTransition(
                    transitionCandidate.decision,
                    diagnosisAlert: diagnosisAlert,
                    aggregateAlert: aggregateAlert
                ) {
                    // Superseded by a broader outage/recovery notification.
                    // Deliberately not committed: an elided alert must not burn
                    // the per-host cooldown, or a second outage inside the
                    // window would produce no notification at all.
                } else {
                    alertEngine.commit(transitionCandidate)
                    alerts.append(transitionCandidate.decision)
                }
            } else if previousStatus != health.status {
                // No deliverable candidate (alert type off or cooldown):
                // still drive suppression bookkeeping from the OBSERVED
                // transition, otherwise recovery-suppression IDs go stale
                // and swallow a later genuine recovery (or a recovery fires
                // with no preceding down alert).
                if health.status == .down {
                    _ = broadOutageCoordinator.shouldSuppressTransition(
                        .hostDown(hostID: result.hostID),
                        diagnosisAlert: diagnosisAlert,
                        aggregateAlert: aggregateAlert
                    )
                } else if previousStatus == .down {
                    _ = broadOutageCoordinator.shouldSuppressTransition(
                        .recovered(hostID: result.hostID),
                        diagnosisAlert: diagnosisAlert,
                        aggregateAlert: aggregateAlert
                    )
                }
            }
            publishAlerts(alerts)
        } else if let host, host.notifications == .muted,
                  previousStatus == .down, health.status != .down {
            // A muted host that recovers must still consume any outage
            // recovery-suppression marker, or a later standalone recovery is
            // silently swallowed.
            _ = broadOutageCoordinator.shouldSuppressTransition(
                .recovered(hostID: result.hostID),
                diagnosisAlert: nil,
                aggregateAlert: nil
            )
        }
        publishSnapshot()
    }

    public func upsertHost(_ host: HostConfig) async {
        await refreshHostCache()
        let previous = hostByID[host.id]
        guard previous != host else {
            publishSnapshot()
            return
        }
        await hostStore.upsert(host)
        await refreshHostCache()
        if let previous, !previous.hasSameMeasurementEndpoint(as: host) {
            healthByHost[host.id] = HostHealth(hostID: host.id, thresholds: host.thresholds)
            samplesByHost[host.id] = SampleSeries(hostID: host.id)
        } else {
            healthByHost[host.id, default: HostHealth(hostID: host.id, thresholds: host.thresholds)].thresholds = host.thresholds
        }
        if let previous,
           previous.isEnabled == host.isEnabled,
           previous.hasSameProbeConfiguration(as: host) {
            publishSnapshot()
        } else {
            await restartScheduler(refreshCache: false)
        }
    }

    @discardableResult
    public func reconcileAcceptedHostState(_ state: SharedHostStoreState) async -> RuntimeSnapshot {
        await refreshHostCache()
        let previousHostsByID = hostByID
        let acceptedHosts = HostConfig.sanitizedHosts(state.hosts)
        let acceptedHostsByID = Dictionary(uniqueKeysWithValues: acceptedHosts.map { ($0.id, $0) })
        let previousEnabledHostsByID = previousHostsByID.filter { $0.value.isEnabled }
        let acceptedEnabledHostsByID = acceptedHostsByID.filter { $0.value.isEnabled }
        let requiresProbeRestart = previousEnabledHostsByID.keys != acceptedEnabledHostsByID.keys
            || acceptedEnabledHostsByID.contains { id, host in
                guard let previous = previousEnabledHostsByID[id] else { return true }
                return !previous.hasSameProbeConfiguration(as: host)
            }

        await hostStore.reconcile(
            hosts: acceptedHosts,
            primaryHostID: state.primaryHostID ?? state.selectedHostID ?? cachedPrimaryHostID
        )
        await refreshHostCache()

        let acceptedHostIDs = Set(acceptedHostsByID.keys)
        healthByHost = healthByHost.filter { acceptedHostIDs.contains($0.key) }
        samplesByHost = samplesByHost.filter { acceptedHostIDs.contains($0.key) }
        for host in acceptedHosts {
            if let previous = previousHostsByID[host.id],
               !previous.hasSameMeasurementEndpoint(as: host) {
                healthByHost[host.id] = HostHealth(hostID: host.id, thresholds: host.thresholds)
                samplesByHost[host.id] = SampleSeries(hostID: host.id)
            } else if healthByHost[host.id] != nil {
                healthByHost[host.id]?.thresholds = host.thresholds
            }
        }

        if requiresProbeRestart {
            await restartScheduler(refreshCache: false)
        } else {
            publishSnapshot()
        }
        return makeSnapshot()
    }

    public func deleteHost(_ id: UUID) async {
        await hostStore.delete(id)
        await refreshHostCache()
        healthByHost.removeValue(forKey: id)
        samplesByHost.removeValue(forKey: id)
        await restartScheduler(refreshCache: false)
    }

    public func removeStarlinkHosts() async -> [UUID] {
        await refreshHostCache()
        let ids = cachedHosts.filter { $0.method == .starlink }.map(\.id)
        guard !ids.isEmpty else { return [] }
        for id in ids {
            await hostStore.delete(id)
            healthByHost.removeValue(forKey: id)
            samplesByHost.removeValue(forKey: id)
        }
        await refreshHostCache()
        await restartScheduler(refreshCache: false)
        return ids
    }

    public func selectPrimaryHost(_ id: UUID) async {
        await hostStore.selectPrimaryHost(id)
        await refreshHostCache()
        publishSnapshot()
    }

    public func setAllowsLocalNetworkProbes(_ isEnabled: Bool) async {
        guard allowsLocalNetworkProbes != isEnabled else { return }
        allowsLocalNetworkProbes = isEnabled
        await restartScheduler(refreshCache: false)
    }

    public func setCadenceInputs(_ inputs: CadenceInputs) async {
        await scheduler.setCadenceInputs(inputs)
    }

    public func updateNotificationRules(_ rules: NotificationRuleSet) {
        alertEngine.rules = rules
    }

    public enum AlertDelivery: Sendable {
        case delivered, suppressed, retry, unconfirmed
    }

    public func attemptNetworkChange(
        previousGateway: String, currentGateway: String,
        deliver: @Sendable (AlertDecision) async -> AlertDelivery
    ) async -> AlertDelivery {
        guard !isDestructiveReset else { return .suppressed }
        guard networkChangeDeliveryID == nil else { return .retry }
        guard let decision = alertEngine.networkChangeCandidate(
                previousGateway: previousGateway, currentGateway: currentGateway
              ) else { return .suppressed }
        let deliveryID = UUID()
        networkChangeDeliveryID = deliveryID
        let outcome = await deliver(decision)
        // A reset may have retired this delivery and admitted a new one.
        guard networkChangeDeliveryID == deliveryID else { return outcome == .delivered ? .delivered : .suppressed }
        networkChangeDeliveryID = nil
        if outcome == .delivered { alertEngine.commitNetworkChange() }
        return outcome
    }

    @available(*, deprecated, message: "Use attemptNetworkChange to commit cooldown only on confirmed delivery")
    public func evaluateNetworkChange(previousGateway: String?, currentGateway: String?, at date: Date = Date()) -> AlertDecision? {
        alertEngine.evaluateNetworkChange(previousGateway: previousGateway, currentGateway: currentGateway, at: date)
    }

    public func evaluateInternetLoss(results: [PingResult], at date: Date = Date()) -> AlertDecision? {
        alertEngine.evaluateInternetLoss(results: results, at: date)
    }

    public func reset() async {
        // Coalesce only while the destructive phase is actually running.
        // During the final apply step (restart/stop/pause), isDestructiveReset
        // is already false: wait for that task, then run a full reset so data
        // ingested after deleteAll is not silently kept.
        if let activeResetTask {
            if isDestructiveReset {
                emitLifecycleTestEvent(.resetCoalesced)
                await activeResetTask.value
                return
            }
            await activeResetTask.value
            await reset()
            return
        }
        // Enter the destructive phase synchronously (no await before this
        // write) so no lifecycle op can install a consumer while history is
        // being deleted. Starts requested during the reset are recorded and
        // applied by the final step instead.
        lifecycleGeneration &+= 1
        let resetGeneration = lifecycleGeneration
        // An earlier stop still flushing history must not close streams once
        // reset resumes monitoring; a stop requested during reset is applied
        // by the reset's final lifecycle step with a fresh token.
        pendingFullStopToken = nil
        isDestructiveReset = true
        measurementRequestDuringReset = nil
        let task = Task { await self.performReset(generation: resetGeneration) }
        activeResetTask = task
        emitLifecycleTestEvent(.resetStarted)
        await task.value
    }

    private func performReset(generation: UInt) async {
        // Retire and join the result consumer before the first suspension: a
        // result delivered during the awaits below would re-create health,
        // sample, history, and alert state from the pre-reset session.
        // restartScheduler at the end installs a fresh consumer.
        await stopMeasurementSession(generation: generation)
        await historyWriter?.discardPending()
        await hostStore.reset()
        await refreshHostCache()
        healthByHost.removeAll()
        samplesByHost.removeAll()
        pendingAlertEvents.clear()
        broadOutageCoordinator.reset()
        networkChangeDeliveryID = nil
        alertEngine.resetState()
        await historyStore?.deleteAll()
        isDestructiveReset = false
        // Apply the latest requested lifecycle op: nothing requested means
        // the reset's own restart (monitoring resumes, as before); a stop or
        // pause asked for during the reset wins over it.
        let request = measurementRequestDuringReset ?? .restart
        measurementRequestDuringReset = nil
        switch request {
        case .restart:
            await restartScheduler(refreshCache: false)
        case .stop:
            await stop()
        case .stopMeasurements:
            await stopMeasurements()
        }
        activeResetTask = nil
    }

    public func historySamples(hostID: UUID, since: Date, limit: Int = 10_000) async -> [PingResult] {
        await historyWriter?.flushNow()
        return await historyStore?.samples(hostID: hostID, since: since, limit: limit) ?? []
    }

    public func exportHistory(host: HostConfig, since: Date, format: HistoryExportFormat, to url: URL) async throws -> Int {
        await historyWriter?.flushNow()
        guard let historyStore else { return 0 }
        return try await historyStore.exportSamples(host: host, since: since, format: format, to: url)
    }

    private func refreshHostCache() async {
        let configuration = await hostStore.configuration()
        cachedHosts = HostConfig.sanitizedHosts(configuration.hosts)
        let updatedHosts = Dictionary(uniqueKeysWithValues: cachedHosts.map { ($0.id, $0) })
        // Host IDs survive endpoint edits, but their cooldowns, streaks
        // and broad outage membership belong to the old endpoint.
        var retainedIDs = Set(updatedHosts.keys)
        for (id, previous) in hostByID where updatedHosts[id]?.hasSameMeasurementEndpoint(as: previous) != true {
            broadOutageCoordinator.retireEndpoint(id)
            retainedIDs.remove(id)
        }
        hostByID = updatedHosts
        let primaryID = configuration.primaryID
        cachedPrimaryHostID = cachedHosts.contains { $0.id == primaryID } ? primaryID : HostConfig.preferredPrimary(in: cachedHosts)?.id
        cachedPrimaryIsExplicit = configuration.primaryIsExplicit && cachedPrimaryHostID == primaryID
        alertEngine.prune(activeHostIDs: retainedIDs)
    }

    private func publishSnapshot() {
        continuation?.yield(makeSnapshot())
    }

    private func makeSnapshot() -> RuntimeSnapshot {
        RuntimeSnapshot(
            hosts: cachedHosts,
            primaryHostID: cachedPrimaryHostID,
            primaryIsExplicit: cachedPrimaryIsExplicit,
            healthByHost: healthByHost,
            samplesByHost: samplesByHost
        )
    }

    private func publishAlerts(_ decisions: [AlertDecision]) {
        guard !decisions.isEmpty else { return }
        latestAlertSequence += 1
        let event = RuntimeAlertEvent(
            decisions: decisions, hosts: cachedHosts, sequence: latestAlertSequence,
            pathOutageID: broadOutageCoordinator.pathOutageID
        )
        pendingAlertEvents.append(event)
        if let waiter = alertWaiter, let next = pendingAlertEvents.popFirst() {
            alertWaiter = nil
            waiter.resume(returning: next)
        }
    }

    private func clearContinuation(token: UUID) {
        guard continuationToken == token else { return }
        continuation = nil
        continuationToken = nil
    }

    private func cancelAlertDelivery(token: UUID) {
        guard alertContinuationToken == token else { return }
        alertContinuationToken = nil
        alertDeliveryFinished = true
        alertWaiter?.resume(returning: nil)
        alertWaiter = nil
    }

    private func shouldSuppressDiagnosisAlert(_ alert: AlertDecision) -> Bool {
        switch alert {
        case let .remoteServiceDown(hostIDs):
            let mutedHostIDs = Set(cachedHosts.filter { $0.notifications == .muted }.map(\.id))
            return !hostIDs.isEmpty && hostIDs.allSatisfy { id in
                mutedHostIDs.contains(id)
            }
        default:
            return false
        }
    }

}

public extension HostConfig {
    /// Endpoint identity excludes presentation and scheduling preferences.
    func hasSameMeasurementEndpoint(as other: HostConfig) -> Bool {
        address == other.address && port == other.port
            && probeConfigurationMethodKey == other.probeConfigurationMethodKey
    }
}

/// A batch of alert decisions produced by a single ingested result, together with
/// the host list needed to render them. Delivered on ``PingRuntime/alerts()``, a
/// transition-safe stream that preserves all edges until its finite buffer is
/// under pressure, then coalesces only complete undelivered state cycles.
public struct RuntimeAlertEvent: Sendable, Equatable {
    public let decisions: [AlertDecision]
    public let hosts: [HostConfig]
    /// Runtime publication order. Zero preserves synthetic event construction.
    public let sequence: UInt64

    /// Repeated diagnoses share this ID until the path recovers, even
    /// when the user's rules suppress the recovery notification.
    public let pathOutageID: UUID?

    public init(decisions: [AlertDecision], hosts: [HostConfig], sequence: UInt64 = 0, pathOutageID: UUID? = nil) {
        self.pathOutageID = pathOutageID
        self.decisions = decisions
        self.hosts = hosts
        self.sequence = sequence
    }
}

/// Finite alert storage that preserves a valid transition timeline.
///
/// Once capacity is exceeded, the buffer remembers the last edge handed to the
/// consumer for each host and for the aggregate path. All still-pending edges
/// for that identity can then be replaced by the single edge required to reach
/// the newest state. A complete unobserved down/recovery cycle becomes no edge.
struct RuntimeAlertEventBuffer {
    private enum TransitionIdentity: Hashable {
        case host(UUID)
        case path
    }

    private enum InformationalIdentity: Hashable {
        case highLatency(UUID)
        case networkChange
        case networkStatus
    }

    private struct Entry {
        let eventID: UUID
        let decision: AlertDecision
        let hosts: [HostConfig]
        let sequence: UInt64
        let pathOutageID: UUID?
    }

    let capacity: Int
    private var entries: [Entry] = []
    private var deliveredTransitionState: [TransitionIdentity: Bool] = [:]
    private var isCoalescingUnderPressure = false

    init(capacity: Int) {
        self.capacity = max(1, capacity)
    }

    mutating func clear() {
        entries.removeAll()
        deliveredTransitionState.removeAll()
        isCoalescingUnderPressure = false
    }

    mutating func append(_ event: RuntimeAlertEvent) {
        let eventID = UUID()
        for decision in event.decisions {
            entries.append(Entry(
                eventID: eventID, decision: decision, hosts: event.hosts,
                sequence: event.sequence, pathOutageID: event.pathOutageID
            ))
        }
        if entries.count > capacity {
            isCoalescingUnderPressure = true
        }
        if isCoalescingUnderPressure {
            coalescePendingState()
        }
    }

    mutating func popFirst() -> RuntimeAlertEvent? {
        guard let first = entries.first else { return nil }
        let matchingCount = entries.prefix { $0.eventID == first.eventID }.count
        let matchingEntries = Array(entries.prefix(matchingCount))
        entries.removeFirst(matchingCount)
        for entry in matchingEntries {
            if let (identity, isActive) = Self.transition(for: entry.decision) {
                deliveredTransitionState[identity] = isActive
            }
        }
        if entries.isEmpty {
            isCoalescingUnderPressure = false
        }
        return RuntimeAlertEvent(
            decisions: matchingEntries.map(\.decision),
            hosts: matchingEntries.last?.hosts ?? first.hosts,
            sequence: first.sequence,
            pathOutageID: first.pathOutageID
        )
    }

    /// Once delivery falls behind, reduce every transition identity to the one
    /// edge (if any) needed to move from the last delivered state to the latest
    /// pending state. Complete down/recovery cycles disappear together.
    private mutating func coalescePendingState() {
        var latestTransition: [TransitionIdentity: (isActive: Bool, index: Int)] = [:]
        var latestInformational: [InformationalIdentity: Int] = [:]
        for (index, entry) in entries.enumerated() {
            if let (identity, isActive) = Self.transition(for: entry.decision) {
                latestTransition[identity] = (isActive, index)
            } else if let identity = Self.informationalIdentity(for: entry.decision) {
                latestInformational[identity] = index
            }
        }

        var retainedIndices = Set(latestInformational.values)
        for (identity, pending) in latestTransition
        where deliveredTransitionState[identity, default: false] != pending.isActive {
            retainedIndices.insert(pending.index)
        }
        entries = entries.enumerated().compactMap { index, entry in
            retainedIndices.contains(index) ? entry : nil
        }
        if entries.count > capacity {
            let overflowCount = entries.count - capacity
            for entry in entries.prefix(overflowCount) {
                if let (identity, isActive) = Self.transition(for: entry.decision) {
                    deliveredTransitionState[identity] = isActive
                }
            }
            entries.removeFirst(overflowCount)
        }
    }

    private static func transition(for decision: AlertDecision) -> (identity: TransitionIdentity, isActive: Bool)? {
        switch decision {
        case let .hostDown(hostID):
            (.host(hostID), true)
        case let .recovered(hostID):
            (.host(hostID), false)
        case .internetLoss, .localNetworkDown, .ispPathDown, .upstreamDown, .remoteServiceDown, .pathDegraded:
            (.path, true)
        case .pathRecovered:
            (.path, false)
        case .highLatency, .networkChange, .networkStatus:
            nil
        }
    }

    private static func informationalIdentity(for decision: AlertDecision) -> InformationalIdentity? {
        switch decision {
        case let .highLatency(hostID):
            .highLatency(hostID)
        case .networkChange:
            .networkChange
        case .networkStatus:
            .networkStatus
        case .hostDown, .recovered, .internetLoss, .localNetworkDown, .ispPathDown,
             .upstreamDown, .remoteServiceDown, .pathDegraded, .pathRecovered:
            nil
        }
    }
}

public struct RuntimeSnapshot: Sendable, Equatable {
    public var hosts: [HostConfig]
    public var primaryHostID: UUID?
    public var primaryIsExplicit: Bool
    public var healthByHost: [UUID: HostHealth]
    public var samplesByHost: [UUID: SampleSeries]

    public init(
        hosts: [HostConfig],
        primaryHostID: UUID?,
        primaryIsExplicit: Bool = false,
        healthByHost: [UUID: HostHealth],
        samplesByHost: [UUID: SampleSeries]
    ) {
        self.hosts = hosts
        self.primaryHostID = primaryHostID
        self.primaryIsExplicit = primaryIsExplicit
        self.healthByHost = healthByHost
        self.samplesByHost = samplesByHost
    }

    public var primaryHost: HostConfig? {
        hosts.first { $0.id == primaryHostID } ?? HostConfig.preferredPrimary(in: hosts)
    }

    public var primaryHealth: HostHealth? {
        guard let id = primaryHost?.id else { return nil }
        return healthByHost[id]
    }

    public var primarySeries: SampleSeries? {
        guard let id = primaryHost?.id else { return nil }
        return samplesByHost[id]
    }
}
