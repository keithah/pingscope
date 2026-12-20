import XCTest
@testable import PingScopeCore

final class BoundedFIFOBufferTests: XCTestCase {
    func testBoundedFIFOBufferOverwritesOldestElementAndKeepsFIFOOrder() {
        var buffer = BoundedFIFOBuffer<String>(capacity: 3)

        XCTAssertNil(buffer.append("one"))
        XCTAssertNil(buffer.append("two"))
        XCTAssertNil(buffer.append("three"))
        XCTAssertEqual(buffer.append("four"), "one")
        XCTAssertEqual(buffer.count, 3)
        XCTAssertEqual(buffer.popFirst(), "two")
        XCTAssertEqual(buffer.popFirst(), "three")
        XCTAssertEqual(buffer.popFirst(), "four")
        XCTAssertNil(buffer.popFirst())
    }
}

final class DebugLogTests: XCTestCase {
    private var logDirectory: URL?
    private var previousLogURLOverride: String?

    override func setUpWithError() throws {
        previousLogURLOverride = getenv("PINGSCOPE_DEBUG_LOG_URL").map { String(cString: $0) }
        try super.setUpWithError()
        #if DEBUG
        // Isolate: never truncate/write the developer's real debug log.
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("PingScopeDebugLogTests-\(UUID().uuidString)", isDirectory: true)
        logDirectory = directory
        setenv("PINGSCOPE_DEBUG_LOG_URL", directory.appendingPathComponent("pingscope-debug.log").path, 1)
        #else
        throw XCTSkip("DebugLog file isolation requires a Debug build; the Release log must remain untouched.")
        #endif
    }

    override func tearDownWithError() throws {
        if let previousLogURLOverride {
            setenv("PINGSCOPE_DEBUG_LOG_URL", previousLogURLOverride, 1)
        } else {
            unsetenv("PINGSCOPE_DEBUG_LOG_URL")
        }
        previousLogURLOverride = nil
        if let logDirectory {
            try? FileManager.default.removeItem(at: logDirectory)
        }
        logDirectory = nil
        try super.tearDownWithError()
    }
    func testWriteBurstUsesBoundedPendingQueueAndFlushPersistsNewestMarker() async {
        DebugLog.clear()
        await DebugLog.flush()

        for index in 0..<10_000 {
            DebugLog.write("burst-\(index)-" + String(repeating: "x", count: 96))
            XCTAssertLessThanOrEqual(DebugLog.pendingWriteCount, DebugLog.pendingWriteCapacity)
        }
        DebugLog.write("burst-final-marker")
        await DebugLog.flush()

        let tail = await DebugLog.recentText(maxBytes: 4_096)
        XCTAssertTrue(tail.contains("burst-final-marker"), "flush must persist the newest retained write")
    }

    func testFlushIsBarrierForWritesIssuedBeforeIt() async {
        DebugLog.clear()
        await DebugLog.flush()

        DebugLog.write("before-flush-1")
        DebugLog.write("before-flush-2")
        await DebugLog.flush()

        let text = await DebugLog.recentText(maxBytes: 1_024)
        XCTAssertTrue(text.contains("before-flush-1"))
        XCTAssertTrue(text.contains("before-flush-2"))
    }

    func testClearSeparatesQueuedDrainFromPostClearWritesAndDropAccounting() async {
        DebugLog.clear()
        await DebugLog.flush()

        // Freeze the actual serial writer so the pre-clear drain, clear
        // barrier, and post-clear overload are queued in a deterministic order.
        DebugLog.queue.suspend()
        DebugLog.write("pre-clear-marker")
        DebugLog.clear()
        for index in 0..<(DebugLog.pendingWriteCapacity + 100) {
            DebugLog.write("post-clear-\(index)")
        }
        DebugLog.write("post-clear-final-marker")
        DebugLog.queue.resume()

        await DebugLog.flush()
        let text = await DebugLog.recentText(maxBytes: 512 * 1_024)

        XCTAssertFalse(text.contains("pre-clear-marker"))
        XCTAssertTrue(text.contains("post-clear-final-marker"))
        XCTAssertTrue(
            text.contains("dropped 102 queued log message(s)"),
            "post-clear overload accounting must survive the clear barrier"
        )
    }

    func testRecentTextReturnsOnlyRequestedTail() async {
        DebugLog.clear()
        await DebugLog.flush()
        DebugLog.write("head-marker-" + String(repeating: "a", count: 2_048))
        DebugLog.write("tail-marker")
        await DebugLog.flush()

        let tail = await DebugLog.recentText(maxBytes: 64)

        XCTAssertLessThanOrEqual(tail.utf8.count, 64)
        XCTAssertTrue(tail.contains("tail-marker"))
        XCTAssertFalse(tail.contains("head-marker"))
    }

    func testOverrideFilePermissionsAreTightenedWithoutChangingParentDirectory() async throws {
        let directory = try XCTUnwrap(logDirectory)
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o755]
        )
        let logURL = directory.appendingPathComponent("pingscope-debug.log")
        XCTAssertTrue(FileManager.default.createFile(
            atPath: logURL.path,
            contents: Data(),
            attributes: [.posixPermissions: 0o644]
        ))

        DebugLog.write("permissions-marker")
        await DebugLog.flush()

        let writtenText = try String(contentsOf: logURL, encoding: .utf8)
        XCTAssertTrue(writtenText.contains("permissions-marker"))

        let dirPerms = try XCTUnwrap(
            FileManager.default.attributesOfItem(atPath: directory.path)[.posixPermissions] as? NSNumber
        ).intValue
        let filePerms = try XCTUnwrap(
            FileManager.default.attributesOfItem(atPath: logURL.path)[.posixPermissions] as? NSNumber
        ).intValue
        XCTAssertEqual(dirPerms & 0o777, 0o755, "override parent directory permissions must stay unchanged")
        XCTAssertEqual(filePerms & 0o777, 0o600, "pre-existing log file must be tightened to 0600")
    }
}
