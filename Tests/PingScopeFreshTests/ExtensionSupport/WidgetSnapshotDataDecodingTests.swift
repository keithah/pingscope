import Foundation
import XCTest
@testable import PingScopeExtensionSupport

final class WidgetSnapshotDataDecodingTests: XCTestCase {
    func testLegacyWidgetMatchesLatestResultsByIDAndSanitizesLatency() throws {
        let a = UUID(), b = UUID(), c = UUID(), unmeasured = UUID()
        let timestamp = Date(timeIntervalSince1970: 1_800_000_000)
        let hosts = [a, b, c, unmeasured, a].map {
            LegacyWidgetData.SimplifiedHost(id: $0, name: $0.uuidString, address: "fixture.example")
        }
        for invalid in [Double.nan, .infinity, -.infinity, -1, .greatestFiniteMagnitude] {
            let results: [LegacyWidgetData.SimplifiedPingResult] = [
                .init(hostID: b, latencyMS: 27, isSuccess: false, timestamp: timestamp),
                .init(hostID: a, latencyMS: 43, isSuccess: true, timestamp: timestamp),
                .init(hostID: UUID(), latencyMS: 35, isSuccess: true, timestamp: timestamp),
                .init(hostID: c, latencyMS: invalid, isSuccess: true, timestamp: timestamp),
                .init(hostID: a, latencyMS: 51, isSuccess: true, timestamp: timestamp.addingTimeInterval(-1))
            ]
            for index in results.indices {
                let rotated = Array(results[index...]) + Array(results[..<index])
                let rows = LegacyWidgetData(results: rotated, hosts: hosts, lastUpdate: timestamp).hostResults
                XCTAssertEqual(rows.map(\.host.id), [a, b, c])
                XCTAssertEqual(rows.map(\.result.hostID), [a, b, c])
                XCTAssertEqual(rows.map(\.result.latencyMS), [43, nil, invalid == .greatestFiniteMagnitude ? 3_600_000 : nil])
                XCTAssertEqual(rows.map(\.result.missingLatencyLabel), ["--", "Timeout", "--"])
            }
        }
    }

    func testStoppedMonitoringSurvivesRoundTripAndDoesNotClaimLiveConnectivity() throws {
        let payload = Data("""
        {"hosts":[], "networkStatus":"connected", "generatedAt":0,
         "monitoring":{"isActive":false, "scope":"focused"}}
        """.utf8)
        let snapshot = try JSONDecoder().decode(WidgetSnapshotData.self, from: payload)
        let restored = try JSONDecoder().decode(WidgetSnapshotData.self, from: JSONEncoder().encode(snapshot))
        XCTAssertEqual(restored.pendingMeasurementLabel, "Idle")
        XCTAssertEqual(restored.statusLabel(at: restored.generatedAt), "Idle")
        XCTAssertEqual(restored.statusLabel(at: restored.generatedAt.addingTimeInterval(3600)), "Stale")
    }

    func testDuplicateHostIDsAndMutatedHealthKeepOneConsistentWidgetRow() throws {
        let id = UUID()
        let payload = Data("""
        {"hosts":[{"id":"\(id)","displayName":"First"},{"id":"\(id)","displayName":"Second"}],
         "health":[{"hostID":"\(id)","status":"healthy"}], "networkStatus":"connected", "generatedAt":0}
        """.utf8)
        var snapshot = try JSONDecoder().decode(WidgetSnapshotData.self, from: payload)
        XCTAssertEqual(snapshot.pendingMeasurementLabel, "Waiting")
        XCTAssertEqual(snapshot.hosts.map(\.displayName), ["First"])
        XCTAssertEqual(snapshot.statusLabel(at: snapshot.generatedAt), "Live")
        snapshot.health[0].status = "down"
        XCTAssertEqual(snapshot.primaryHealth?.status, "down")
        snapshot.health.removeAll()
        XCTAssertTrue(snapshot.healthByHostID.isEmpty)
    }

    func testWidgetTargetDecodesValidCustomColorThroughProductionPresentation() throws {
        let hostID = UUID(uuidString: "00000000-0000-0000-0000-0000000000A1")!
        let customColor: [String: Any] = [
            "light": ["red": 0.2, "green": 0.4, "blue": 0.8],
            "dark": ["red": 0.3, "green": 0.5, "blue": 0.9],
        ]

        let snapshot = try decodeSnapshot(hostID: hostID, displayColor: customColor)
        let expected = WidgetGraphDisplayColor(
            light: WidgetGraphRGB(red: 0.2, green: 0.4, blue: 0.8),
            dark: WidgetGraphRGB(red: 0.3, green: 0.5, blue: 0.9)
        )

        XCTAssertEqual(snapshot.hosts.count, 1)
        XCTAssertEqual(snapshot.hosts[0].displayColor?.light.red, 0.2)
        XCTAssertEqual(snapshot.graphPresentation.legend.first?.displayColor, expected)
        XCTAssertEqual(snapshot.graphPresentation.legend.first?.latencyIdentityColor, expected)
    }

    func testWidgetTargetRetainsHostAndFallsBackToAutomaticForMalformedColors() throws {
        let hostID = UUID(uuidString: "00000000-0000-0000-0000-0000000000A2")!
        let validRGB: [String: Any] = ["red": 0.2, "green": 0.4, "blue": 0.8]
        let cases: [(String, Any?)] = [
            ("legacy absent field", nil),
            ("missing channel", [
                "light": ["red": 0.2, "green": 0.4],
                "dark": validRGB,
            ]),
            ("wrong type", [
                "light": ["red": "invalid", "green": 0.4, "blue": 0.8],
                "dark": validRGB,
            ]),
            ("negative component", [
                "light": ["red": -0.1, "green": 0.4, "blue": 0.8],
                "dark": validRGB,
            ]),
            ("component above one", [
                "light": validRGB,
                "dark": ["red": 0.2, "green": 1.1, "blue": 0.8],
            ]),
        ]

        for (name, displayColor) in cases {
            let snapshot: WidgetSnapshotData
            do {
                snapshot = try decodeSnapshot(hostID: hostID, displayColor: displayColor)
            } catch {
                XCTFail("\(name) dropped the complete widget snapshot: \(error)")
                continue
            }
            assertAutomaticFallback(snapshot, hostID: hostID, name: name)
        }
    }

    func testWidgetTargetProductionPresentationRejectsInvalidInMemoryAdaptiveColor() throws {
        let hostID = UUID(uuidString: "00000000-0000-0000-0000-0000000000A3")!
        var snapshot = try decodeSnapshot(
            hostID: hostID,
            displayColor: [
                "light": ["red": 0.2, "green": 0.4, "blue": 0.8],
                "dark": ["red": 0.3, "green": 0.5, "blue": 0.9],
            ]
        )
        snapshot.hosts[0].displayColor = WidgetSnapshotData.DisplayColor(
            light: WidgetSnapshotData.RGB(red: .infinity, green: 0.4, blue: 0.8),
            dark: WidgetSnapshotData.RGB(red: 0.2, green: 0.4, blue: 0.8)
        )

        XCTAssertEqual(
            snapshot.graphPresentation.legend.first?.displayColor,
            .automatic(for: hostID)
        )
    }

    func testWidgetTargetTreatsNonFiniteJSONNumberAsAutomaticWhenRepresentable() throws {
        let hostID = UUID(uuidString: "00000000-0000-0000-0000-0000000000A4")!
        let payload = Data("""
        {
          "version":1,
          "primaryHostID":"\(hostID.uuidString)",
          "hosts":[{
            "id":"\(hostID.uuidString)",
            "displayName":"Host",
            "address":"host.example",
            "method":"tcp",
            "isPrimary":true,
            "displayColor":{
              "light":{"red":1e999,"green":0.4,"blue":0.8},
              "dark":{"red":0.2,"green":0.4,"blue":0.8}
            }
          }],
          "health":[],
          "recentSamples":[],
          "networkStatus":"connected",
          "generatedAt":0
        }
        """.utf8)

        let snapshot = try JSONDecoder().decode(WidgetSnapshotData.self, from: payload)
        assertAutomaticFallback(snapshot, hostID: hostID, name: "non-finite component")
    }

    func testDecodesSnapshotWithMissingAndMalformedOptionalFields() throws {
        let hostID = UUID()
        let secondHostID = UUID()
        let payload: [String: Any] = [
            "version": 99,
            "hosts": [
                ["id": hostID.uuidString],
                ["displayName": "missing id"],
                ["id": secondHostID.uuidString, "displayName": "Second", "address": "b.example", "method": "tcp", "isPrimary": false],
            ],
            "health": [
                ["hostID": hostID.uuidString, "status": "healthy", "latencyMilliseconds": 1e300, "consecutiveFailureCount": 0],
                ["hostID": hostID.uuidString, "status": "down", "latencyMilliseconds": 12.5, "consecutiveFailureCount": 3],
            ],
            "recentSamples": [
                ["id": UUID().uuidString, "hostID": hostID.uuidString, "timestamp": 100, "latencyMilliseconds": -5],
            ],
            "generatedAt": 0,
        ]
        let snapshot = try JSONDecoder().decode(
            WidgetSnapshotData.self,
            from: JSONSerialization.data(withJSONObject: payload)
        )
        // Malformed host element dropped, others kept with defaults.
        XCTAssertEqual(snapshot.hosts.map(\.id), [hostID, secondHostID])
        XCTAssertEqual(snapshot.hosts.first?.displayName, "")
        // Duplicate health IDs must not trap; last wins for the lookup.
        XCTAssertEqual(snapshot.healthByHostID[hostID]?.status, "down")
        XCTAssertEqual(snapshot.healthByHostID[hostID]?.latencyMilliseconds, 12.5)
        // Absurd latencies are clamped/rejected rather than rendered.
        XCTAssertEqual(snapshot.recentSamples.first?.latencyMilliseconds, nil)
        XCTAssertEqual(snapshot.networkStatus, "")
    }

    func testExplicitEmptySnapshotPreservesNetworkStatusAndStaleBoundary() throws {
        let generatedAt = Date(timeIntervalSince1970: 1_800_000_000)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        for (status, label) in [
            ("notConnected", "Offline"), ("noIPAddress", "No IP"),
            ("noInternet", "No Internet"), ("connected", "Live"),
        ] {
            let payload: [String: Any] = [
                "hosts": [], "networkStatus": status,
                "generatedAt": "2027-01-15T08:00:00Z",
            ]
            let snapshot = try decoder.decode(
                WidgetSnapshotData.self,
                from: JSONSerialization.data(withJSONObject: payload)
            )
            XCTAssertTrue(snapshot.hosts.isEmpty, status)
            XCTAssertEqual(snapshot.generatedAt, generatedAt, status)
            XCTAssertEqual(snapshot.statusLabel(at: generatedAt.addingTimeInterval(3_599)), label, status)
            XCTAssertEqual(snapshot.statusLabel(at: generatedAt.addingTimeInterval(3_600)), "Stale", status)
        }
    }

    func testUnusableHostListsRejectPrimarySnapshotForLegacyFallback() throws {
        let cases: [(String, Any?)] = [
            ("missing", nil), ("null", NSNull()),
            ("object", ["id": UUID().uuidString]), ("string", "invalid"),
            ("invalid IDs", [["id": "invalid"], ["displayName": "missing ID"]]),
            ("non-host rows", [NSNull(), true, 3] as [Any]),
        ]
        for (name, hosts) in cases {
            var payload: [String: Any] = ["networkStatus": "connected", "generatedAt": 0]
            payload["hosts"] = hosts
            let data = try JSONSerialization.data(withJSONObject: payload)
            XCTAssertThrowsError(try JSONDecoder().decode(WidgetSnapshotData.self, from: data), name)
        }
    }

    private func decodeSnapshot(hostID: UUID, displayColor: Any?) throws -> WidgetSnapshotData {
        var host: [String: Any] = [
            "id": hostID.uuidString,
            "displayName": "Host",
            "address": "host.example",
            "method": "tcp",
            "isPrimary": true,
        ]
        if let displayColor {
            host["displayColor"] = displayColor
        }
        let payload: [String: Any] = [
            "version": 1,
            "primaryHostID": hostID.uuidString,
            "hosts": [host],
            "health": [],
            "recentSamples": [],
            "networkStatus": "connected",
            "generatedAt": 0,
        ]
        return try JSONDecoder().decode(
            WidgetSnapshotData.self,
            from: JSONSerialization.data(withJSONObject: payload)
        )
    }

    private func assertAutomaticFallback(
        _ snapshot: WidgetSnapshotData,
        hostID: UUID,
        name: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let automatic = WidgetGraphDisplayColor.automatic(for: hostID)
        XCTAssertEqual(snapshot.hosts.count, 1, name, file: file, line: line)
        XCTAssertEqual(snapshot.hosts.first?.id, hostID, name, file: file, line: line)
        XCTAssertNil(snapshot.hosts.first?.displayColor, name, file: file, line: line)
        XCTAssertEqual(snapshot.graphPresentation.legend.first?.displayColor, automatic, name, file: file, line: line)
        XCTAssertEqual(snapshot.graphPresentation.legend.first?.latencyIdentityColor, automatic, name, file: file, line: line)
    }
}
