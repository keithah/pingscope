import Foundation
import PingScopeCore
import XCTest

final class NotificationRuleCommitTests: XCTestCase {
    func testCommittedThresholdsMatchRoundTripWithoutClampingDraftAssignments() throws {
        var rules = NotificationRuleSet()
        rules.cooldown = .seconds(86_401)
        rules.latencyThreshold = .milliseconds(3_600_001)
        XCTAssertEqual(rules.cooldown, .seconds(86_401), "typing must not apply the commit ceiling")
        XCTAssertEqual(rules.latencyThreshold, .milliseconds(3_600_001))

        rules.commitCooldown(rules.cooldown)
        rules.commitLatencyThreshold(rules.latencyThreshold)
        XCTAssertEqual(rules.cooldown, .seconds(86_400))
        XCTAssertEqual(rules.latencyThreshold, .milliseconds(3_600_000))
        let decoded = try JSONDecoder().decode(NotificationRuleSet.self, from: JSONEncoder().encode(rules))
        XCTAssertEqual(decoded, rules, "relaunch must retain the rules that became active at commit")

        rules.commitCooldown(.seconds(45))
        rules.commitLatencyThreshold(.milliseconds(123.5))
        XCTAssertEqual(rules.cooldown, .seconds(45))
        XCTAssertEqual(rules.latencyThreshold, .milliseconds(123.5))
        rules.commitCooldown(.seconds(-1))
        rules.commitLatencyThreshold(.zero)
        XCTAssertEqual(rules.cooldown, .zero)
        XCTAssertEqual(rules.latencyThreshold, .milliseconds(1))
    }
}
