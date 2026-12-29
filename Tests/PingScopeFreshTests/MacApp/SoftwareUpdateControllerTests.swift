import XCTest
@testable import PingScope

final class SoftwareUpdateControllerTests: XCTestCase {
    private let validKey = Data(repeating: 0x5A, count: 32).base64EncodedString()
    private let validFeed = "https://updates.example.org/appcast.xml"

    @MainActor
    func testBusyAndRequestedFeedbackReturnToLiveUpdaterSettings() async throws {
        final class Updater: SoftwareUpdating {
            var acceptsUpdateChecks = false
            var automaticChecksEnabled = false
            var requests = 0
            func requestUpdateCheck() { requests += 1 }
        }
        let updater = Updater()
        let controller = SoftwareUpdateController(updater: updater, feedbackDuration: .milliseconds(20))
        XCTAssertTrue(controller.isAvailable)
        XCTAssertFalse(controller.canCheckForUpdates)
        XCTAssertTrue(controller.statusMessage.contains("are off"))
        controller.checkForUpdates()
        XCTAssertNil(controller.lastCheckRequestedAt)
        XCTAssertEqual(updater.requests, 0)
        XCTAssertEqual(controller.statusMessage, "An update check or download is already in progress.")
        updater.acceptsUpdateChecks = true
        controller.checkForUpdates()
        XCTAssertNotNil(controller.lastCheckRequestedAt)
        XCTAssertEqual(updater.requests, 1)
        updater.automaticChecksEnabled = true
        XCTAssertEqual(controller.statusMessage, "Update check requested.")
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while controller.transientStatusMessage != nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(controller.statusMessage, "Automatic update checks are enabled.")
    }

    @MainActor
    func testUnconfiguredControllerRecordsTheRequestWithoutStartingAnUpdate() {
        let controller = SoftwareUpdateController(bundle: Bundle(for: SoftwareUpdateControllerTests.self))
        XCTAssertFalse(controller.isAvailable)
        XCTAssertFalse(controller.canCheckForUpdates)
        XCTAssertNil(controller.lastCheckRequestedAt)
        controller.checkForUpdates()
        XCTAssertNotNil(controller.lastCheckRequestedAt)
        XCTAssertFalse(controller.canCheckForUpdates)
        #if canImport(Sparkle) && !APPSTORE
        XCTAssertEqual(controller.statusMessage, "Software update feed is not configured for this build.")
        #elseif !APPSTORE
        XCTAssertEqual(controller.statusMessage, "Update checks are unavailable in this build.")
        #endif
    }

    func testDeveloperIDPlistHasAUsableSparkleFeedAndPublicKey() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let data = try Data(contentsOf: root.appendingPathComponent("Configuration/Info.plist"))
        let info = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        XCTAssertTrue(SoftwareUpdateController.isConfigured(
            feedURL: info["SUFeedURL"] as? String, publicKey: info["SUPublicEDKey"] as? String
        ))
    }

    func testValidHTTPSFeedAndThirtyTwoByteKeyAreConfigured() {
        XCTAssertTrue(SoftwareUpdateController.publicKeyIsConfigured(validKey))
        XCTAssertTrue(SoftwareUpdateController.isConfigured(feedURL: validFeed, publicKey: validKey))
    }

    func testHTTPSFeedSchemeIsCaseInsensitive() {
        XCTAssertTrue(
            SoftwareUpdateController.isConfigured(
                feedURL: "HTTPS://updates.example.org/appcast.xml",
                publicKey: validKey
            )
        )
    }

    func testPlaceholderOrWrongLengthKeysAreRejected() {
        XCTAssertFalse(SoftwareUpdateController.publicKeyIsConfigured("REPLACE_WITH_PUBLIC_KEY"))
        XCTAssertFalse(SoftwareUpdateController.publicKeyIsConfigured(nil))
        XCTAssertFalse(SoftwareUpdateController.publicKeyIsConfigured(""))
        XCTAssertFalse(
            SoftwareUpdateController.publicKeyIsConfigured(Data(repeating: 1, count: 16).base64EncodedString())
        )
        XCTAssertFalse(
            SoftwareUpdateController.isConfigured(
                feedURL: validFeed,
                publicKey: Data(repeating: 1, count: 16).base64EncodedString()
            )
        )
    }

    func testNonHTTPSOrExampleFeedsAreRejected() {
        XCTAssertFalse(
            SoftwareUpdateController.isConfigured(
                feedURL: "http://updates.example.org/appcast.xml",
                publicKey: validKey
            )
        )
        XCTAssertFalse(
            SoftwareUpdateController.isConfigured(
                feedURL: "https://example.com/appcast.xml",
                publicKey: validKey
            )
        )
        XCTAssertFalse(
            SoftwareUpdateController.isConfigured(
                feedURL: "https://cdn.example.com/appcast.xml",
                publicKey: validKey
            )
        )
        XCTAssertFalse(SoftwareUpdateController.isConfigured(feedURL: "https:///appcast.xml", publicKey: validKey))
        XCTAssertFalse(SoftwareUpdateController.isConfigured(feedURL: nil, publicKey: validKey))
    }

    func testLegitimateHostsContainingExampleAreNotTreatedAsPlaceholders() {
        XCTAssertTrue(
            SoftwareUpdateController.isConfigured(
                feedURL: "https://updates.myexample.com/appcast.xml",
                publicKey: validKey
            )
        )
        XCTAssertTrue(
            SoftwareUpdateController.isConfigured(
                feedURL: "https://example.community/appcast.xml",
                publicKey: validKey
            )
        )
    }
}
