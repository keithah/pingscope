import Foundation
#if os(macOS)
import Darwin
#endif

public struct AsyncProcessResult: Sendable {
    public let terminationStatus: Int32
    public let standardOutput: Data
    public let standardError: Data
    /// True when either stream hit its byte cap and reading stopped there
    /// (the pipe is then closed, which ends runaway producers via SIGPIPE
    /// instead of letting them run to timeout).
    public let outputWasTruncated: Bool
}

public enum AsyncProcessError: Error, Equatable, Sendable {
    case timedOut
    case unavailable
}

public enum AsyncProcess {
#if os(macOS)
    private static let defaultExecutionResources = AsyncProcessExecutionResources(maxConcurrentRuns: 32)
#endif

    public static func run(
        executablePath: String,
        arguments: [String],
        timeout: Duration? = nil,
        maxOutputBytes: Int = 1_048_576,
        logger: (@Sendable (String) -> Void)? = nil
    ) async throws -> AsyncProcessResult {
#if os(macOS)
        return try await run(
            executablePath: executablePath,
            arguments: arguments,
            timeout: timeout,
            maxOutputBytes: maxOutputBytes,
            logger: logger,
            executionResources: defaultExecutionResources
        )
#else
        throw AsyncProcessError.unavailable
#endif
    }

#if os(macOS)
    static func run(
        executablePath: String,
        arguments: [String],
        timeout: Duration? = nil,
        maxOutputBytes: Int = 1_048_576,
        logger: (@Sendable (String) -> Void)? = nil,
        executionResources: AsyncProcessExecutionResources
    ) async throws -> AsyncProcessResult {
        try await executionResources.withRunPermit {
            try await runAdmitted(
                executablePath: executablePath,
                arguments: arguments,
                timeout: timeout,
                maxOutputBytes: maxOutputBytes,
                logger: logger,
                readerWorkerPool: executionResources.readerWorkerPool
            )
        }
    }

    private static func runAdmitted(
        executablePath: String,
        arguments: [String],
        timeout: Duration?,
        maxOutputBytes: Int,
        logger: (@Sendable (String) -> Void)?,
        readerWorkerPool: AsyncProcessWorkerPool
    ) async throws -> AsyncProcessResult {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = arguments

        let output = Pipe()
        let error = Pipe()
        process.standardOutput = output
        process.standardError = error
        // Do not inherit the app's stdin, DYLD environment, or working
        // directory: children read /dev/null, a scrubbed environment, and a
        // fixed cwd regardless of caller state.
        process.standardInput = FileHandle.nullDevice
        process.environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("DYLD_") }
        process.currentDirectoryURL = URL(fileURLWithPath: "/")

        let outputReadHandle = output.fileHandleForReading
        let errorReadHandle = error.fileHandleForReading
        let outputReader = AsyncProcessPipeReader(
            handle: outputReadHandle,
            maxBytes: maxOutputBytes,
            workerPool: readerWorkerPool
        )
        let errorReader = AsyncProcessPipeReader(
            handle: errorReadHandle,
            maxBytes: maxOutputBytes,
            workerPool: readerWorkerPool
        )
        let box = ProcessBox(
            outputReader: outputReader,
            errorReader: errorReader,
            logger: logger
        )
        return try await withTaskCancellationHandler {
            do {
                try Task.checkCancellation()
                try process.run()
                box.markLaunchFinished(processID: process.processIdentifier)
            } catch {
                box.markLaunchFinished(processID: nil)
                await box.finishOperationAndWaitForTermination()
                throw error
            }

            async let outputResult = outputReader.readWithTruncation()
            async let errorResult = errorReader.readWithTruncation()

            var waitError: Error?
            do {
                if let timeout {
                    try await process.waitForTermination(timeout: timeout, box: box)
                } else {
                    await process.waitForTermination(box: box)
                }
            } catch {
                waitError = error
            }

            // The process has terminated (or timed out and termination was
            // requested). Drain whatever is buffered, but do not wait forever
            // for pipe EOF: a grandchild that inherited stdout/stderr may
            // hold it open long after the parent exited.
            box.cancelReaders()

            let output = await outputResult
            let errorOutput = await errorResult
            let result = AsyncProcessResult(
                // terminationStatus traps while the process is still running
                // (timeout path: KILL sent but reap not yet observed).
                terminationStatus: process.isRunning ? -1 : process.terminationStatus,
                standardOutput: output.data,
                standardError: errorOutput.data,
                outputWasTruncated: output.truncated || errorOutput.truncated
            )
            // Atomically close the operation boundary and join any cleanup
            // installed by a cancellation handler before returning to caller.
            await box.finishOperationAndWaitForTermination()
            // Cancellation after launch must surface as CancellationError, not
            // as a plausible-looking result: callers distinguish "cancelled"
            // from "ran and failed" (a signal death looks identical otherwise).
            try Task.checkCancellation()
            if let waitError {
                throw waitError
            }
            return result
        } onCancel: {
            box.terminateDetached()
        }
    }
#endif
}

#if os(macOS)
final class AsyncProcessExecutionResources: @unchecked Sendable {
    let maximumConcurrentRuns: Int
    let maximumConcurrentReaderOperations: Int
    let readerWorkerPool: AsyncProcessWorkerPool
    private let runPermitPool: AsyncPermitPool

    init(maxConcurrentRuns: Int) {
        let maximumConcurrentRuns = max(1, maxConcurrentRuns)
        let maximumConcurrentReaderOperations = maximumConcurrentRuns * 2
        self.maximumConcurrentRuns = maximumConcurrentRuns
        self.maximumConcurrentReaderOperations = maximumConcurrentReaderOperations
        self.runPermitPool = AsyncPermitPool(permits: maximumConcurrentRuns)
        self.readerWorkerPool = AsyncProcessWorkerPool(
            maxConcurrentOperations: maximumConcurrentReaderOperations,
            name: "com.pingscope.async-process.pipe-reader"
        )
    }

    func withRunPermit<Result: Sendable>(
        _ operation: @escaping @Sendable () async throws -> Result
    ) async throws -> Result {
        try await runPermitPool.acquire()
        let lease = AsyncPermitLease(pool: runPermitPool)
        do {
            try Task.checkCancellation()
            let result = try await operation()
            await lease.release()
            return result
        } catch {
            await lease.release()
            throw error
        }
    }
}

struct AsyncProcessInstanceIdentity: Equatable, Hashable, Sendable {
    let processID: pid_t
    let startSeconds: UInt64
    let startMicroseconds: UInt64
}

/// A PID plus its captured kernel start time. Re-reading the identity before
/// every operation prevents an exited descendant's reused numeric PID from
/// being treated as the process captured before TERM grace.
struct AsyncProcessCapturedProcess: @unchecked Sendable {
    let identity: AsyncProcessInstanceIdentity
    private let currentIdentity: @Sendable (pid_t) -> AsyncProcessInstanceIdentity?

    init(
        identity: AsyncProcessInstanceIdentity,
        currentIdentity: @escaping @Sendable (pid_t) -> AsyncProcessInstanceIdentity?
    ) {
        self.identity = identity
        self.currentIdentity = currentIdentity
    }

    var isCurrent: Bool {
        currentIdentity(identity.processID) == identity
    }

    @discardableResult
    func performIfCurrent(_ operation: (pid_t) -> Void) -> Bool {
        guard isCurrent else { return false }
        operation(identity.processID)
        return true
    }
}

private final class ProcessBox: @unchecked Sendable {
    private static let termGracePeriod = Duration.milliseconds(200)
    private let outputReader: AsyncProcessPipeReader
    private let errorReader: AsyncProcessPipeReader
    private let lifetime = AsyncProcessLifetimeState()
    private let logger: (@Sendable (String) -> Void)?
    private let lock = NSLock()
    private var terminationTask: Task<Void, Never>?
    private var launchFinished = false
    private var operationFinished = false

    init(
        outputReader: AsyncProcessPipeReader,
        errorReader: AsyncProcessPipeReader,
        logger: (@Sendable (String) -> Void)?
    ) {
        self.outputReader = outputReader
        self.errorReader = errorReader
        self.logger = logger
    }

    func terminateAndWait() async {
        if let terminationTask = requestTermination() {
            await terminationTask.value
        }
    }

    func terminateDetached() {
        _ = requestTermination()
    }

    func cancelReaders() {
        outputReader.cancel()
        errorReader.cancel()
    }

    func markLaunchFinished(processID: pid_t?) {
        if let processID, processID > 0 {
            lifetime.markLaunched(processID: processID, identity: currentProcessIdentity(processID))
        }
        lock.lock()
        launchFinished = true
        lock.unlock()
    }

    func markProcessReaped() {
        lifetime.markReaped()
    }

    func finishOperationAndWaitForTermination() async {
        let terminationTask = lock.withLock { () -> Task<Void, Never>? in
            operationFinished = true
            return self.terminationTask
        }
        if let terminationTask {
            await terminationTask.value
        }
    }

    /// Cancellation handlers are synchronous and frequently run on the main
    /// actor. They only install this one cleanup owner; all blocking process
    /// work and the bounded TERM/KILL escalation happen off-thread.
    private func requestTermination() -> Task<Void, Never>? {
        lock.lock()
        if let terminationTask {
            lock.unlock()
            return terminationTask
        }
        guard !operationFinished else {
            lock.unlock()
            return nil
        }
        // Readers own their handles. Cancellation is only a flag here; the
        // reader closes after its active read returns, never concurrently.
        outputReader.cancel()
        errorReader.cancel()
        let task = Task(priority: .utility) { [self] in
            await AsyncProcessBlockingExecutor.run {
                self.terminateAndEscalate()
            }
        }
        terminationTask = task
        lock.unlock()
        return task
    }

    private func terminateAndEscalate() {
        // Cancellation may arrive before `Process.run()` assigns a PID. Wait
        // for that synchronous launch attempt to finish so cleanup cannot miss
        // a child that appears just after an early no-op signal.
        while true {
            lock.lock()
            let didFinishLaunching = launchFinished
            lock.unlock()
            if didFinishLaunching { break }
            Thread.sleep(forTimeInterval: 0.001)
        }

        guard let root = lifetime.captureUnreapedProcess(currentIdentity: currentProcessIdentity) else { return }
        let parentProcessID = root.identity.processID
        let rootIdentity = root.identity
        // Capture the complete tree before TERM. Once the parent exits its
        // children are reparented, so a later parent-PID lookup can no longer
        // find the survivors that still require escalation.
        let descendants = captureDescendantProcesses(of: parentProcessID, expectedRootIdentity: rootIdentity)
        descendants.reversed().forEach { descendant in
            descendant.performIfCurrent { signalProcess($0, signal: SIGTERM) }
        }
        _ = lifetime.signalIfUnreaped { _ in
            root.performIfCurrent { signalProcess($0, signal: SIGTERM) }
        }

        // During the grace period, keep re-capturing: a child forked after
        // the initial capture (while the parent is still alive to be found
        // by direct child-process lookup) must be TERM'd when discovered. Once the parent
        // exits its children are reparented and the same lookup can no longer
        // find late spawns, so this polling is the only window that works.
        var allDescendants = descendants
        var knownIdentities = Set(descendants.map(\.identity))
        let deadline = ContinuousClock.now.advanced(by: Self.termGracePeriod)
        while ContinuousClock.now < deadline {
            Thread.sleep(forTimeInterval: 0.01)
            // Expected-root check: if the parent exited and its PID was
            // reused within the grace window, a parent-PID lookup would find the new
            // process's children — never signal another tree.
            let lateDescendants = captureDescendantProcesses(
                of: parentProcessID,
                expectedRootIdentity: rootIdentity,
                excluding: knownIdentities,
                deadline: deadline
            )
            for descendant in lateDescendants {
                knownIdentities.insert(descendant.identity)
            }
            for descendant in lateDescendants {
                descendant.performIfCurrent { signalProcess($0, signal: SIGTERM) }
                allDescendants.append(descendant)
            }
        }

        // Escalate every captured survivor independently of the parent's
        // status. The parent commonly exits on TERM while a child ignores it.
        allDescendants.reversed().forEach { descendant in
            descendant.performIfCurrent { signalProcess($0, signal: SIGKILL) }
        }
        _ = lifetime.signalIfUnreaped { _ in
            root.performIfCurrent { signalProcess($0, signal: SIGKILL) }
        }
        // KILL cannot be ignored, but death/reaping is not instantaneous —
        // under load it can exceed the 200ms TERM grace, which made
        // cancellation return while a captured descendant was still
        // technically alive. Wait for the pid to actually disappear
        // (bounded at 2s for a pathological process). Pid existence, not
        // proc identity: a zombie fails proc_pidinfo (identity gone) while
        // its pid still exists until init reaps it.
        let killDeadline = ContinuousClock.now.advanced(by: .seconds(2))
        while allDescendants.contains(where: { Self.processExists($0.identity.processID) }),
              ContinuousClock.now < killDeadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
    }

    private static func processExists(_ processID: pid_t) -> Bool {
        if Darwin.kill(processID, 0) == 0 { return true }
        return errno == EPERM
    }

    private func signalProcess(_ processID: pid_t, signal: Int32) {
        guard processID > 0 else { return }
        if Darwin.kill(processID, signal) != 0, errno != ESRCH {
            logger?("async process signal \(signal) failed errno=\(errno)")
        }
    }

    private func captureDescendantProcesses(
        of rootProcessID: pid_t,
        expectedRootIdentity: AsyncProcessInstanceIdentity? = nil,
        excluding knownIdentities: Set<AsyncProcessInstanceIdentity> = [],
        deadline: ContinuousClock.Instant? = nil
    ) -> [AsyncProcessCapturedProcess] {
        guard rootProcessID > 0,
              let rootIdentity = currentProcessIdentity(rootProcessID) else { return [] }
        if let expectedRootIdentity, rootIdentity != expectedRootIdentity { return [] }
        // Cleanup must not itself become the denial of service: a forking
        // child would otherwise keep the walk ahead of any signal forever.
        // Bound the walk by time, and honour an enclosing TERM grace deadline
        // so a late sweep cannot delay escalation past that budget.
        let ownDeadline = ContinuousClock.now.advanced(by: .seconds(2))
        let captureDeadline = deadline.map { min($0, ownDeadline) } ?? ownDeadline
        var descendants: [AsyncProcessCapturedProcess] = []
        var pendingParents = [
            AsyncProcessCapturedProcess(
                identity: rootIdentity,
                currentIdentity: currentProcessIdentity
            ),
        ]
        var seen = Set([rootProcessID])

        captureLoop: while let parent = pendingParents.popLast() {
            if ContinuousClock.now >= captureDeadline {
                logger?("async process descendant capture truncated count=\(descendants.count)")
                break
            }
            guard parent.isCurrent else { continue }
            let childProcessIDs = directChildProcessIDs(of: parent.identity.processID)
            // Recheck the parent after the lookup: its PID may have been
            // reaped and reused while the lookup ran. Discard children from a
            // replacement tree.
            guard parent.isCurrent else { continue }
            for childProcessID in childProcessIDs
                where childProcessID > 0 && seen.insert(childProcessID).inserted {
                guard let identity = currentProcessIdentity(childProcessID) else { continue }
                let child = AsyncProcessCapturedProcess(
                    identity: identity,
                    currentIdentity: currentProcessIdentity
                )
                if knownIdentities.contains(identity) {
                    pendingParents.append(child)
                    continue
                }
                if ContinuousClock.now >= captureDeadline {
                    logger?("async process descendant capture truncated count=\(descendants.count)")
                    break captureLoop
                }
                descendants.append(child)
                pendingParents.append(child)
            }
        }
        return descendants
    }

    private func directChildProcessIDs(of parentProcessID: pid_t) -> [pid_t] {
        guard parentProcessID > 0 else { return [] }
        // Direct kernel lookup: fast, complete, and it spawns no helper whose
        // own lifetime would need to be bounded by the TERM grace budget.
        var capacity = 64
        let maximumCapacity = 65_536
        while capacity <= maximumCapacity {
            var buffer = [pid_t](repeating: 0, count: capacity)
            let byteCount = Int32(capacity * MemoryLayout<pid_t>.size)
            let result = proc_listchildpids(parentProcessID, &buffer, byteCount)
            if result < 0 {
                logger?("async process descendant discovery failed errno=\(errno)")
                return []
            }
            let count = Int(result)
            if count < capacity {
                return Array(buffer.prefix(count)).filter { $0 > 0 }
            }
            capacity *= 2
        }
        return []
    }

}

private func currentProcessIdentity(_ processID: pid_t) -> AsyncProcessInstanceIdentity? {
    guard processID > 0 else { return nil }
    var info = proc_bsdinfo()
    let expectedSize = Int32(MemoryLayout<proc_bsdinfo>.size)
    let actualSize = proc_pidinfo(
        processID,
        PROC_PIDTBSDINFO,
        0,
        &info,
        expectedSize
    )
    guard actualSize == expectedSize, info.pbi_pid == UInt32(processID) else { return nil }
    return AsyncProcessInstanceIdentity(
        processID: processID,
        startSeconds: info.pbi_start_tvsec,
        startMicroseconds: info.pbi_start_tvusec
    )
}

/// Runs process-management work that may block (process lookup, waitpid, and bounded
/// grace sleeps) on bounded OperationQueue workers instead of Swift's
/// cooperative executor.
final class AsyncProcessWorkerPool: @unchecked Sendable {
    private let operationQueue: OperationQueue

    init(maxConcurrentOperations: Int, name: String = "com.pingscope.async-process.worker") {
        let operationQueue = OperationQueue()
        operationQueue.name = name
        operationQueue.qualityOfService = .utility
        operationQueue.maxConcurrentOperationCount = max(1, maxConcurrentOperations)
        self.operationQueue = operationQueue
    }

    func run<Result: Sendable>(
        _ operation: @escaping @Sendable () -> Result
    ) async -> Result {
        await withCheckedContinuation { continuation in
            operationQueue.addOperation {
                continuation.resume(returning: operation())
            }
        }
    }
}

enum AsyncProcessBlockingExecutor {
    private static let workerPool = AsyncProcessWorkerPool(
        maxConcurrentOperations: 8,
        name: "com.pingscope.async-process.blocking"
    )

    static func run(_ operation: @escaping @Sendable () -> Void) async {
        await workerPool.run(operation)
    }

    static func run(
        on workerPool: AsyncProcessWorkerPool,
        _ operation: @escaping @Sendable () -> Void
    ) async {
        await workerPool.run(operation)
    }
}

/// Tracks the launched process identity and Foundation's reap notification.
/// Holding the lock across the signal closes the check/signal race with the
/// notification; the captured kernel identity also rejects PID reuse before
/// that notification reaches the lifetime owner.
final class AsyncProcessLifetimeState: @unchecked Sendable {
    private let lock = NSLock()
    private var processID: pid_t?
    private var launchIdentity: AsyncProcessInstanceIdentity?
    private var isReaped = false

    func markLaunched(processID: pid_t, identity: AsyncProcessInstanceIdentity? = nil) {
        lock.withLock {
            self.processID = processID
            launchIdentity = identity
            isReaped = false
        }
    }

    func captureUnreapedProcess(
        currentIdentity: @escaping @Sendable (pid_t) -> AsyncProcessInstanceIdentity?
    ) -> AsyncProcessCapturedProcess? {
        lock.withLock {
            guard !isReaped, let processID, let identity = launchIdentity,
                  identity.processID == processID,
                  currentIdentity(processID) == identity else { return nil }
            return AsyncProcessCapturedProcess(identity: identity, currentIdentity: currentIdentity)
        }
    }

    func markReaped() {
        lock.withLock { isReaped = true }
    }

    @discardableResult
    func signalIfUnreaped(_ signal: (pid_t) -> Void) -> Bool {
        lock.withLock {
            guard !isReaped, let processID, processID > 0 else { return false }
            signal(processID)
            return true
        }
    }
}

struct AsyncProcessPipeOperations: @unchecked Sendable {
    let read: @Sendable (Int) -> Data?
    let close: @Sendable () -> Void
    /// Polls briefly for readability. Returns true when a read should be
    /// attempted (data available, EOF, or error), false on timeout so the
    /// reader can re-check its cancellation flag. Nil for test doubles,
    /// which keep the immediate-read behaviour.
    let waitForReadable: (@Sendable () -> Bool)?

    init(
        read: @escaping @Sendable (Int) -> Data?,
        close: @escaping @Sendable () -> Void,
        waitForReadable: (@Sendable () -> Bool)? = nil
    ) {
        self.read = read
        self.close = close
        self.waitForReadable = waitForReadable
    }

    init(handle: FileHandle) {
        read = { byteCount in
            // One POSIX read returns the available bytes. Foundation's
            // read(upToCount:) can wait to fill the chunk while a writer stays open.
            var data = Data(count: byteCount)
            let count = data.withUnsafeMutableBytes { buffer in
                var count: Int
                repeat {
                    count = Darwin.read(handle.fileDescriptor, buffer.baseAddress, buffer.count)
                } while count < 0 && errno == EINTR
                return count
            }
            guard count >= 0 else { return nil }
            data.count = count
            return data
        }
        close = {
            try? handle.close()
        }
        waitForReadable = {
            var pollFD = pollfd(fd: handle.fileDescriptor, events: Int16(POLLIN), revents: 0)
            while true {
                let result = poll(&pollFD, 1, 50)
                if result > 0 {
                    return true
                }
                if result == 0 {
                    return false
                }
                if errno != EINTR {
                    // Surface the error via the read itself.
                    return true
                }
            }
        }
    }
}

/// Owns a pipe's read handle for its entire lifetime. Cancellation is a flag;
/// only the dispatch-queue reader closes the handle, after any active read has
/// returned, so FileHandle is never closed concurrently with a read.
final class AsyncProcessPipeReader: @unchecked Sendable {
    private static let defaultWorkerPool = AsyncProcessWorkerPool(
        // Two readers are used per subprocess. This remains well above the
        // app's host fan-out while placing a hard ceiling on blocking reads.
        maxConcurrentOperations: 64,
        name: "com.pingscope.async-process.pipe-reader"
    )

    private let operations: AsyncProcessPipeOperations
    private let maxBytes: Int
    private let workerPool: AsyncProcessWorkerPool
    private let lock = NSLock()
    private var isCancelled = false

    convenience init(
        handle: FileHandle,
        maxBytes: Int,
        workerPool: AsyncProcessWorkerPool? = nil
    ) {
        self.init(
            maxBytes: maxBytes,
            operations: AsyncProcessPipeOperations(handle: handle),
            workerPool: workerPool ?? Self.defaultWorkerPool
        )
    }

    init(
        maxBytes: Int,
        operations: AsyncProcessPipeOperations,
        workerPool: AsyncProcessWorkerPool? = nil
    ) {
        self.maxBytes = maxBytes
        self.operations = operations
        self.workerPool = workerPool ?? Self.defaultWorkerPool
    }

    func cancel() {
        lock.withLock { isCancelled = true }
    }

    func read() async -> Data {
        await readWithTruncation().data
    }

    func readWithTruncation() async -> (data: Data, truncated: Bool) {
        await workerPool.run {
            self.readBlocking()
        }
    }

    private func readBlocking() -> (data: Data, truncated: Bool) {
        defer { operations.close() }
        var data = Data()
        var truncated = false
        // After cancellation we still drain already-buffered output, but
        // only a bounded number of chunks: a grandchild trickling bytes
        // forever must not keep the reader (and the run permit) hostage
        // just because every poll slice reports readable.
        var postCancelChunks = 0
        let maxPostCancelChunks = 32

        while true {
            let cancelled = lock.withLock { isCancelled }
            if cancelled {
                guard operations.waitForReadable != nil else { return (data, truncated) }
                postCancelChunks += 1
                if postCancelChunks > maxPostCancelChunks {
                    return (data, truncated)
                }
            }
            if let waitForReadable = operations.waitForReadable {
                if waitForReadable() {
                    // Data, EOF, or an error to surface: fall through to the
                    // read even when cancelled, so buffered output written
                    // before termination is not discarded.
                } else if cancelled {
                    // No data within a poll slice and cancellation was
                    // requested: stop instead of blocking forever behind a
                    // writer (e.g. a grandchild) that never closes the pipe.
                    // This is early termination, not a byte-cap hit.
                    return (data, truncated)
                } else {
                    continue
                }
            } else if cancelled {
                return (data, truncated)
            }
            guard let chunk = operations.read(8_192), !chunk.isEmpty else {
                return (data, truncated)
            }
            // At the cap: stop reading (prior contract — the caller asked
            // for bounded output, and closing the pipe ends runaway
            // producers via SIGPIPE instead of letting them run to
            // timeout) but FLAG the truncation so it isn't silent.
            let remaining = maxBytes - data.count
            if remaining > 0 {
                data.append(chunk.prefix(remaining))
                if chunk.count >= remaining { truncated = true }
            } else {
                truncated = true
            }
            if truncated {
                return (data, truncated)
            }
        }
    }
}

private extension Process {
    func waitForTermination(timeout: Duration, box: ProcessBox) async throws {
        try await withTaskCancellationHandler {
            let _: Void = try await withCheckedThrowingContinuation { continuation in
                let gate = ContinuationGate()
                let timeoutTask = Task {
                    do {
                        try await Task.sleep(for: timeout)
                    } catch {
                        return
                    }
                    guard gate.claim() else { return }
                    await box.terminateAndWait()
                    continuation.resume(throwing: AsyncProcessError.timedOut)
                }
                let resumeSuccess: @Sendable () -> Void = {
                    guard gate.claim() else { return }
                    timeoutTask.cancel()
                    continuation.resume()
                }

                terminationHandler = { _ in
                    box.markProcessReaped()
                    resumeSuccess()
                }
                if !isRunning {
                    box.markProcessReaped()
                    resumeSuccess()
                }
            }
        } onCancel: {
            box.terminateDetached()
        }
    }

    func waitForTermination(box: ProcessBox) async {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let gate = ContinuationGate()
                let resume: @Sendable () -> Void = {
                    guard gate.claim() else { return }
                    continuation.resume()
                }
                terminationHandler = { _ in
                    box.markProcessReaped()
                    resume()
                }
                if !isRunning {
                    box.markProcessReaped()
                    resume()
                }
            }
        } onCancel: {
            box.terminateDetached()
        }
    }
}
#endif
