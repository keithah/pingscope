import Foundation

public protocol PingProbe: Sendable {
    func measure(_ host: HostConfig) async -> PingResult
}

public protocol ProbeFactory: Sendable {
    func makeProbe(for method: PingMethod) async -> any PingProbe
}

public struct HostTester: Sendable {
    private let probeFactory: any ProbeFactory

    public init(probeFactory: any ProbeFactory) {
        self.probeFactory = probeFactory
    }

    public func test(_ host: HostConfig) async -> PingResult {
        guard host.hasSupportedMethod else {
            return .failure(
                hostID: host.id,
                reason: .unknown,
                metadata: ProbeMetadata(note: "Probe method is unsupported by this version")
            ).withHostMetadata(from: host)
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
        return await withTaskGroup(of: HostConfig?.self, returning: HostConfig?.self) { group in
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
        let race = AsyncFirstResult<DetectionOutcome>()
        let detectionTask = BoundedTaskLifetime {
            let outcome = await self.detectCandidateOutcome()
            await race.finish(outcome)
        }
        let timeoutTask = BoundedTaskLifetime {
            do {
                try await Task.sleep(for: timeout)
                await race.finish(.timedOut)
            } catch {
                await race.finish(.cancelled)
            }
        }

        let outcome: DetectionOutcome
        do {
            outcome = try await withTaskCancellationHandler {
                try await race.value()
            } onCancel: {
                detectionTask.task.cancel()
                timeoutTask.task.cancel()
                Task {
                    await race.finish(.cancelled)
                }
            }
        } catch {
            outcome = .cancelled
        }
        // Bounded join: a non-cooperative fetch must not outlive the return
        // unjoined (retaining the client/race graph per detection pass).
        await BoundedTaskLifetime.cancelAndJoin(
            [detectionTask, timeoutTask],
            within: .milliseconds(500),
            log: DebugLog.write
        )
        return outcome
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

    public init(defaultHosts: [HostConfig] = HostConfig.defaultHosts(), primaryHostID: UUID? = nil) {
        let normalized = Self.coalescingManagedDefaultGatewayHosts(
            defaultHosts,
            primaryID: primaryHostID ?? HostConfig.preferredPrimary(in: defaultHosts)?.id
        )
        self.orderedHosts = normalized.hosts
        self.primaryID = normalized.primaryID.flatMap { candidate in
            normalized.hosts.contains { $0.id == candidate } ? candidate : nil
        } ?? HostConfig.preferredPrimary(in: normalized.hosts)?.id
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
        // A local-only primary with no internet host beside it was never a
        // real choice between paths, so the first internet host added takes
        // over. Once one exists, an explicitly chosen router is kept.
        let hadInternetHost = orderedHosts.contains {
            $0.isEnabled && !$0.measuresOnlyLocalNetwork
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
        let primaryIsLocalOnly = orderedHosts.first { $0.id == primaryID }?.measuresOnlyLocalNetwork ?? false
        if primaryID == nil
            || (primaryIsLocalOnly && !hadInternetHost && host.isEnabled && !host.measuresOnlyLocalNetwork) {
            primaryID = HostConfig.preferredPrimary(in: orderedHosts)?.id
        }
        coalesceManagedDefaultGatewayHosts()
    }

    public func delete(_ id: UUID) {
        orderedHosts.removeAll { $0.id == id }
        if primaryID == id {
            primaryID = HostConfig.preferredPrimary(in: orderedHosts)?.id
        }
    }

    public func selectPrimaryHost(_ id: UUID) {
        guard orderedHosts.contains(where: { $0.id == id }) else { return }
        primaryID = id
    }

    public func reset(defaultHosts: [HostConfig] = HostConfig.defaultHosts()) {
        orderedHosts = defaultHosts
        primaryID = HostConfig.preferredPrimary(in: defaultHosts)?.id
        coalesceManagedDefaultGatewayHosts()
    }

    public func reconcile(hosts: [HostConfig], primaryHostID: UUID?) {
        let requestedPrimaryID = primaryHostID ?? primaryID
        let normalized = Self.coalescingManagedDefaultGatewayHosts(
            hosts,
            primaryID: requestedPrimaryID
        )
        orderedHosts = normalized.hosts
        primaryID = normalized.primaryID.flatMap { candidate in
            orderedHosts.contains { $0.id == candidate } ? candidate : nil
        } ?? HostConfig.preferredPrimary(in: orderedHosts)?.id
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

    public func start(hosts: [HostConfig], allowsLocalNetworkProbes: Bool = true) async -> AsyncStream<PingResult> {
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
        // Sanitize like HostTester: an unvalidated zero/negative interval
        // would otherwise busy-loop the scheduler.
        let sanitizedHosts = hosts.compactMap { $0.sanitizedForStorage() }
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
        logger?("scheduler start generation=\(runGeneration) hosts=\(hosts.count) measurable=\(measurableHosts.count) disabled=\(disabledCount) unsupported=\(unsupportedCount) localSuppressed=\(localSuppressedCount) allowsLocal=\(allowsLocalNetworkProbes)")

        for host in measurableHosts {
            let task = BoundedTaskLifetime { [weak self] in
                guard !Task.isCancelled else { return }
                await self?.runLoop(for: host, generation: runGeneration)
            }
            tasks.append(task)
        }

        return stream
    }

    public func stop() async {
        generation += 1
        await stopTasks()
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

public actor PingRuntime {
    public let hostStore: HostStore
    private let scheduler: MeasurementScheduler
    private let historyStore: (any PingHistoryStore)?
    private let historyWriter: HistoryWriteBuffer?
    private var allowsLocalNetworkProbes: Bool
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
    /// Overlapping reset callers await the same owner through deletion and
    /// the final lifecycle handoff, preserving its deferred request slot.
    private var resetTask: Task<Void, Never>?
    private enum MeasurementRequestDuringReset {
        case start
        case stop
        case stopMeasurements
    }

    /// What the last measurement lifecycle op requested while
    /// `isDestructiveReset` was set; nil means nothing was requested and the
    /// reset's own restart applies (monitoring resumes, as before).
    private var measurementRequestDuringReset: MeasurementRequestDuringReset?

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
    private var broadOutageCoordinator = BroadOutageAlertCoordinator()

    public init(
        hostStore: HostStore = HostStore(),
        scheduler: MeasurementScheduler,
        historyStore: (any PingHistoryStore)? = nil,
        allowsLocalNetworkProbes: Bool = true,
        notificationRules: NotificationRuleSet = NotificationRuleSet(),
        logger: (@Sendable (String) -> Void)? = nil
    ) {
        self.hostStore = hostStore
        self.scheduler = scheduler
        self.historyStore = historyStore
        self.historyWriter = historyStore.map { HistoryWriteBuffer(store: $0, logger: logger) }
        self.allowsLocalNetworkProbes = allowsLocalNetworkProbes
        self.alertEngine = AlertDecisionEngine(rules: notificationRules)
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
        if isDestructiveReset {
            // reset() owns measurement startup until its destructive phase
            // finishes; record the request so its final step can apply it.
            measurementRequestDuringReset = .start
            return
        }
        handOffActiveConsumer()
        if refreshCache {
            await refreshHostCache()
            guard generation == lifecycleGeneration else { return }
        }
        let resultStream = await scheduler.start(hosts: cachedHosts.filter(\.isEnabled), allowsLocalNetworkProbes: allowsLocalNetworkProbes)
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
                await self?.ingest(result, measurementGeneration: generation)
            }
        }
        publishSnapshot()
    }

    public func stop() async {
        lifecycleGeneration &+= 1
        let generation = lifecycleGeneration
        if isDestructiveReset {
            measurementRequestDuringReset = .stop
            // A termination caller must await deletion and the owner's final
            // lifecycle handoff, including the deferred stop's history flush.
            // The owner clears isDestructiveReset before replaying stop(), so
            // it never joins itself; a later explicit start still wins.
            await resetTask?.value
            return
        }
        await stopMeasurementSession()
        guard generation == lifecycleGeneration else {
            // Superseded (e.g. a restart began during our awaits): the new
            // session owns the continuation and alert-delivery state; do not
            // finish or mark it finished.
            return
        }
        // Deliberately do not clear pendingAlertEvents here: subscribers
        // drain buffered alerts after stop() (finished stream semantics).
        // reset() is the explicit-state-clearing operation.
        await historyWriter?.flushNow()
        // The flush suspends: a restart that lands during it owns the
        // continuation and alert delivery now, and finishing them here would
        // leave the new session measuring with no live snapshots.
        guard generation == lifecycleGeneration else { return }
        continuation?.finish()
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
            measurementRequestDuringReset = .stopMeasurements
            // The reset owns probe cleanup and the deferred lifecycle handoff.
            // It clears the reset flag before replaying this request, so this
            // join cannot await itself; a later explicit start still wins.
            await resetTask?.value
            return
        }
        await stopMeasurementSession()
        guard generation == lifecycleGeneration else { return }
        publishSnapshot()
    }

    /// Retires the active consumer and stops the scheduler, then waits for
    /// every consumer retired so far to finish ingesting before returning.
    private func stopMeasurementSession() async {
        // Hand off rather than capture: a restart that starts while we are
        // suspended must join this consumer too, not install alongside it.
        handOffActiveConsumer()
        await scheduler.stop()
        await joinRetiringConsumers()
    }

    public func ingest(_ result: PingResult) async {
        await ingest(result, measurementGeneration: nil)
    }

    private func ingest(_ result: PingResult, measurementGeneration: UInt?) async {
        if cachedHosts.isEmpty {
            await refreshHostCache()
        }
        if let measurementGeneration, measurementGeneration != lifecycleGeneration {
            // A retired consumer may still deliver buffered results. Preserve
            // their history without changing the current session's health.
            await historyWriter?.append(result)
            return
        }
        let host = hostByID[result.hostID]
        var health = healthByHost[result.hostID] ?? HostHealth(hostID: result.hostID, thresholds: host?.thresholds ?? .defaults)
        // Each scheduler host loop measures serially, and replacement consumers
        // join their predecessors before consuming. That order remains valid
        // across wall-clock corrections, including when results are buffered
        // until after the old timestamp has passed. Direct ingestion carries
        // no such order guarantee, so older timestamps remain history-only.
        if measurementGeneration == nil,
           let latestTimestamp = health.latestResult?.timestamp,
           result.timestamp < latestTimestamp {
            await historyWriter?.append(result)
            return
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
        if let previous, previous.measurementEndpoint != host.measurementEndpoint {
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
               previous.measurementEndpoint != host.measurementEndpoint {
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

    public func evaluateNetworkChange(previousGateway: String?, currentGateway: String?, at date: Date = Date()) -> AlertDecision? {
        alertEngine.evaluateNetworkChange(previousGateway: previousGateway, currentGateway: currentGateway, at: date)
    }

    public func evaluateInternetLoss(results: [PingResult], at date: Date = Date()) -> AlertDecision? {
        alertEngine.evaluateInternetLoss(results: results, at: date)
    }

    public func reset() async {
        if let resetTask {
            await resetTask.value
            return
        }
        // Enter the destructive phase synchronously (no await before this
        // write) so no lifecycle op can install a consumer while history is
        // being deleted. Starts requested during the reset are recorded and
        // applied by the final step instead.
        lifecycleGeneration &+= 1
        isDestructiveReset = true
        measurementRequestDuringReset = nil
        let task = Task { await performReset() }
        resetTask = task
        await task.value
    }

    private func performReset() async {
        // Retire and join the result consumer before the first suspension: a
        // result delivered during the awaits below would re-create health,
        // sample, history, and alert state from the pre-reset session.
        // restartScheduler at the end installs a fresh consumer.
        await stopMeasurementSession()
        await historyWriter?.discardPending()
        await hostStore.reset()
        await refreshHostCache()
        healthByHost.removeAll()
        samplesByHost.removeAll()
        pendingAlertEvents.clear()
        broadOutageCoordinator.reset()
        alertEngine.resetState()
        await historyStore?.deleteAll()
        isDestructiveReset = false
        // Apply the latest requested run state: nothing requested means the
        // reset's own restart (monitoring resumes, as before). A stop keeps
        // the alert stream open; stopMeasurements only stops probing, so
        // replay the exact requested operation instead of a full stop.
        let request = measurementRequestDuringReset
        measurementRequestDuringReset = nil
        switch request {
        case .none, .start:
            await restartScheduler(refreshCache: false)
        case .stop:
            await stop()
        case .stopMeasurements:
            await stopMeasurements()
        }
        resetTask = nil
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
        cachedHosts = HostConfig.sanitizedHosts(await hostStore.hosts())
        hostByID = Dictionary(uniqueKeysWithValues: cachedHosts.map { ($0.id, $0) })
        let primaryID = await hostStore.primaryHostID()
        cachedPrimaryHostID = cachedHosts.contains { $0.id == primaryID } ? primaryID : HostConfig.preferredPrimary(in: cachedHosts)?.id
        alertEngine.prune(activeHostIDs: Set(cachedHosts.map(\.id)))
    }

    private func publishSnapshot() {
        continuation?.yield(makeSnapshot())
    }

    private func makeSnapshot() -> RuntimeSnapshot {
        RuntimeSnapshot(
            hosts: cachedHosts,
            primaryHostID: cachedPrimaryHostID,
            healthByHost: healthByHost,
            samplesByHost: samplesByHost
        )
    }

    private func publishAlerts(_ decisions: [AlertDecision]) {
        guard !decisions.isEmpty else { return }
        latestAlertSequence += 1
        let event = RuntimeAlertEvent(decisions: decisions, hosts: cachedHosts, sequence: latestAlertSequence)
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

private extension HostConfig {
    var measurementEndpoint: String {
        "\(hasSupportedMethod)|\(method.rawValue)|\(address)|\(port.map(String.init) ?? "")"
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

    public init(decisions: [AlertDecision], hosts: [HostConfig], sequence: UInt64 = 0) {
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
            entries.append(Entry(eventID: eventID, decision: decision, hosts: event.hosts, sequence: event.sequence))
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
            sequence: first.sequence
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
    public var healthByHost: [UUID: HostHealth]
    public var samplesByHost: [UUID: SampleSeries]

    public init(
        hosts: [HostConfig],
        primaryHostID: UUID?,
        healthByHost: [UUID: HostHealth],
        samplesByHost: [UUID: SampleSeries]
    ) {
        self.hosts = hosts
        self.primaryHostID = primaryHostID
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
