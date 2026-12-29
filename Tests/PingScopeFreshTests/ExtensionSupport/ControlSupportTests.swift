import Foundation
import XCTest
@testable import PingScopeCore
@testable import PingScopeExtensionSupport

final class ControlSupportTests: XCTestCase {
    private func withDefaults(_ body: (String) async throws -> Void) async throws {
        let suite = "ControlSupportTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        try await body(suite)
    }

    private func withDefaultsSync(_ body: (UserDefaults) throws -> Void) throws {
        let suite = "ControlSupportTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        try body(defaults)
    }

    private func saveSnapshot(
        in suiteName: String,
        generatedAt: Date,
        isActive: Bool
    ) async throws {
        let host = WidgetHost(
            id: UUID(),
            displayName: "Example",
            address: "1.1.1.1",
            method: .https,
            port: 443,
            isPrimary: true
        )
        let snapshot = WidgetSnapshot(
            primaryHostID: host.id,
            hosts: [host],
            health: [],
            recentSamples: [],
            networkStatus: .connected,
            generatedAt: generatedAt,
            monitoring: WidgetMonitoringContext(isActive: isActive, scope: .focused)
        )
        let saved = await WidgetSnapshotStore(suiteName: suiteName).save(snapshot)
        XCTAssertTrue(saved)
    }

    func testFreshActiveSnapshotReportsMonitoringOn() async throws {
        try await withDefaults { suite in
            try await saveSnapshot(in: suite, generatedAt: Date(), isActive: true)
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))

            let projection = PingScopeExtensionControlStateProjection.load(from: defaults)

            XCTAssertTrue(projection.isMonitoring)
            XCTAssertEqual(projection.statusText, "Monitoring On")
            XCTAssertEqual(projection.symbolName, "wave.3.right.circle.fill")
        }
    }

    func testFutureActiveSnapshotWithinWidgetToleranceReportsMonitoringOff() async throws {
        try await withDefaults { suite in
            try await saveSnapshot(in: suite, generatedAt: Date().addingTimeInterval(30), isActive: true)
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
            let projection = PingScopeExtensionControlStateProjection.load(from: defaults)
            XCTAssertFalse(projection.isMonitoring)
            XCTAssertEqual(projection.statusText, "Monitoring Off")
        }
    }

    func testStaleActiveSnapshotReportsMonitoringOff() async throws {
        try await withDefaults { suite in
            let staleDate = Date().addingTimeInterval(-WidgetTimelineSchedule.staleInterval - 60)
            try await saveSnapshot(in: suite, generatedAt: staleDate, isActive: true)
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))

            let projection = PingScopeExtensionControlStateProjection.load(from: defaults)

            XCTAssertFalse(projection.isMonitoring)
            XCTAssertEqual(projection.statusText, "Monitoring Off")
            XCTAssertEqual(projection.symbolName, "wave.3.right.circle")
        }
    }

    func testMissingGeneratedAtLegacyPayloadReportsMonitoringOff() throws {
        try withDefaultsSync { defaults in
            let legacy: [String: Any] = ["monitoring": ["isActive": true]]
            defaults.set(try JSONSerialization.data(withJSONObject: legacy), forKey: "PingScopeWidgetSnapshot")

            let projection = PingScopeExtensionControlStateProjection.load(from: defaults)

            XCTAssertFalse(projection.isMonitoring)
            XCTAssertEqual(projection.statusText, "Monitoring Off")
        }
    }

    func testUndecodableSnapshotReportsMonitoringOff() throws {
        try withDefaultsSync { defaults in
            defaults.set(Data("not json".utf8), forKey: "PingScopeWidgetSnapshot")

            let projection = PingScopeExtensionControlStateProjection.load(from: defaults)

            XCTAssertFalse(projection.isMonitoring)
            XCTAssertEqual(projection.statusText, "Monitoring Off")
        }
    }

    func testFreshInactiveSnapshotReportsMonitoringOff() async throws {
        try await withDefaults { suite in
            try await saveSnapshot(in: suite, generatedAt: Date(), isActive: false)
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))

            let projection = PingScopeExtensionControlStateProjection.load(from: defaults)

            XCTAssertFalse(projection.isMonitoring)
            XCTAssertEqual(projection.statusText, "Monitoring Off")
            XCTAssertEqual(projection.symbolName, "wave.3.right.circle")
        }
    }
}
