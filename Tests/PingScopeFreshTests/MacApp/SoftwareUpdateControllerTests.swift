import XCTest
@testable import PingScope

final class SoftwareUpdateControllerTests: XCTestCase {
    private let validKey = Data(repeating: 0x5A, count: 32).base64EncodedString()
    private let validFeed = "https://updates.example.org/appcast.xml"

    @MainActor
    func testUnconfiguredControllerCannotCheckForUpdatesAndIgnoresOnlyWhenUnavailable() {
        let controller = SoftwareUpdateController(bundle: Bundle(for: SoftwareUpdateControllerTests.self))
        XCTAssertFalse(controller.isAvailable)
        XCTAssertFalse(controller.canCheckForUpdates)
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
