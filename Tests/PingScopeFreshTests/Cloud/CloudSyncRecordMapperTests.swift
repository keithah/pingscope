import CloudKit
import XCTest
import PingScopeCore
@testable import PingScopeCloudSync

final class CloudSyncRecordMapperTests: XCTestCase {
    func testCloudKitModelConstantsAreStable() {
        XCTAssertEqual(PingScopeCloudKitModel.containerIdentifier, "iCloud.com.hadm.PingScope")
        XCTAssertEqual(PingScopeCloudKitModel.zoneName, "PingScopeHistory")
        XCTAssertEqual(PingScopeCloudKitModel.RecordType.pingSample, "PingSample")
        XCTAssertEqual(PingScopeCloudKitModel.RecordType.monitoredHost, "MonitoredHost")
        XCTAssertEqual(PingScopeCloudKitModel.PingSampleField.hostID, "hostID")
        XCTAssertEqual(PingScopeCloudKitModel.PingSampleField.address, "address")
        XCTAssertEqual(PingScopeCloudKitModel.PingSampleField.method, "method")
        XCTAssertEqual(PingScopeCloudKitModel.PingSampleField.port, "port")
        XCTAssertEqual(PingScopeCloudKitModel.PingSampleField.timestamp, "timestamp")
        XCTAssertEqual(PingScopeCloudKitModel.PingSampleField.latencyMilliseconds, "latencyMs")
        XCTAssertEqual(PingScopeCloudKitModel.PingSampleField.failureReason, "failureReason")
        XCTAssertEqual(PingScopeCloudKitModel.PingSampleField.failureReasonDetail, "failureReasonDetail")
        XCTAssertEqual(PingScopeCloudKitModel.PingSampleField.metadataNote, "metadataNote")
        XCTAssertEqual(PingScopeCloudKitModel.PingSampleField.metadataJSON, "metadataJSON")
        XCTAssertEqual(PingScopeCloudKitModel.PingSampleField.latitude, "latitude")
        XCTAssertEqual(PingScopeCloudKitModel.PingSampleField.longitude, "longitude")
        XCTAssertEqual(PingScopeCloudKitModel.PingSampleField.horizontalAccuracy, "horizontalAccuracy")
        XCTAssertEqual(PingScopeCloudKitModel.PingSampleField.networkName, "networkName")
        XCTAssertEqual(PingScopeCloudKitModel.PingSampleField.networkInterface, "networkInterface")
        XCTAssertEqual(PingScopeCloudKitModel.PingSampleField.networkNameTop, "networkNameTop")
        XCTAssertEqual(PingScopeCloudKitModel.PingSampleField.networkInterfaceTop, "networkInterfaceTop")
        XCTAssertEqual(PingScopeCloudKitModel.PingSampleField.isVPN, "isVPN")
        XCTAssertEqual(PingScopeCloudKitModel.MonitoredHostField.configJSON, "configJSON")
        XCTAssertEqual(PingScopeCloudKitModel.MonitoredHostField.modifiedAt, "modifiedAt")
    }

    func testPingSampleRoundTripsLocatedSampleLosslessly() throws {
        let sample = PingResult(
            id: UUID(uuidString: "11111111-1111-1111-1111-111111111111")!,
            hostID: UUID(uuidString: "22222222-2222-2222-2222-222222222222")!,
            address: "dish.example",
            method: .starlink,
            port: 9_200,
            timestamp: Date(timeIntervalSince1970: 1_750_000_000.125),
            latency: .milliseconds(42.75),
            failureReason: nil,
            metadata: ProbeMetadata(
                note: "connected",
                starlink: StarlinkTelemetry(
                    state: "CONNECTED",
                    popPingDropRate: 0.125,
                    activeAlerts: ["thermal"]
                )
            ),
            location: SampleLocation(
                latitude: 37.7749,
                longitude: -122.4194,
                horizontalAccuracy: 8.5,
                networkName: "Office Wi-Fi",
                networkInterface: "wifi"
            ),
            networkInterface: "wifi",
            networkName: "Office Wi-Fi",
            isVPN: true
        )

        let record = PingSampleRecordMapper.record(from: sample)
        let decoded = try XCTUnwrap(PingSampleRecordMapper.pingResult(from: record))

        XCTAssertEqual(record.recordID.recordName, sample.id.uuidString)
        XCTAssertEqual(record.recordID.zoneID, PingScopeCloudKitModel.zoneID)
        XCTAssertEqual(decoded, sample)
    }

    func testNewFailureReasonsUseLegacyCloudKitWireValueAndKeepNoteDetail() throws {
        let sample = PingResult.failure(
            hostID: UUID(),
            reason: .httpError,
            metadata: ProbeMetadata(note: "HTTP 500 response")
        )

        let record = PingSampleRecordMapper.record(from: sample)

        XCTAssertEqual(
            record[PingScopeCloudKitModel.PingSampleField.failureReason] as? String,
            FailureReason.unknown.rawValue,
            "older CloudKit peers must decode the wire value they know"
        )
        XCTAssertNil(record[PingScopeCloudKitModel.PingSampleField.failureReasonDetail])
        let json = try XCTUnwrap(record[PingScopeCloudKitModel.PingSampleField.metadataJSON] as? String)
        let legacy = try JSONDecoder().decode(ProbeMetadata.self, from: Data(json.utf8))
        XCTAssertEqual(legacy, sample.metadata, "older peers can still decode metadata with the detail key")
        XCTAssertEqual(
            record[PingScopeCloudKitModel.PingSampleField.metadataNote] as? String,
            "HTTP 500 response"
        )
        let decoded = try XCTUnwrap(PingSampleRecordMapper.pingResult(from: record))
        XCTAssertEqual(decoded.failureReason, .httpError)
        XCTAssertEqual(decoded.metadata.note, "HTTP 500 response")

        record[PingScopeCloudKitModel.PingSampleField.metadataJSON] = nil
        record[PingScopeCloudKitModel.PingSampleField.failureReasonDetail] = FailureReason.httpError.rawValue as CKRecordValue
        let standalone = try XCTUnwrap(PingSampleRecordMapper.pingResult(from: record))
        XCTAssertEqual(standalone.failureReason, .httpError)
        XCTAssertEqual(standalone.metadata, sample.metadata)
    }

    func testPingSampleRoundTripsUnlocatedSample() throws {
        let sample = PingResult(
            id: UUID(),
            hostID: UUID(),
            address: "1.1.1.1",
            method: .icmp,
            port: nil,
            timestamp: Date(timeIntervalSince1970: 2_000),
            latency: .milliseconds(7),
            failureReason: nil,
            location: nil,
            networkInterface: "cellular",
            networkName: "Cellular · 5G",
            isVPN: true
        )

        let decoded = try XCTUnwrap(PingSampleRecordMapper.pingResult(
            from: PingSampleRecordMapper.record(from: sample)
        ))

        XCTAssertEqual(decoded, sample)
        XCTAssertNil(decoded.location)
        XCTAssertEqual(decoded.networkInterface, "cellular")
        XCTAssertEqual(decoded.networkName, "Cellular · 5G")
        XCTAssertTrue(decoded.isVPN)
    }

    func testPingSampleRoundTripsFailure() throws {
        let sample = PingResult(
            id: UUID(),
            hostID: UUID(),
            address: "example.com",
            method: .https,
            port: 443,
            timestamp: Date(timeIntervalSince1970: 3_000),
            latency: nil,
            failureReason: .timeout,
            metadata: ProbeMetadata(note: "late")
        )

        let decoded = try XCTUnwrap(PingSampleRecordMapper.pingResult(
            from: PingSampleRecordMapper.record(from: sample)
        ))

        XCTAssertEqual(decoded, sample)
    }

    func testPingSampleRoundTripsAllOptionalNilValues() throws {
        let sample = PingResult(
            id: UUID(),
            hostID: UUID(),
            address: "",
            method: .tcp,
            port: nil,
            timestamp: Date(timeIntervalSince1970: 4_000),
            latency: nil,
            failureReason: nil,
            metadata: ProbeMetadata(),
            location: nil
        )

        let decoded = try XCTUnwrap(PingSampleRecordMapper.pingResult(
            from: PingSampleRecordMapper.record(from: sample)
        ))

        XCTAssertEqual(decoded, sample)
    }

    func testPingSampleDecodeKeepsRowWhenCoordinatesAreInvalid() throws {
        let sample = PingResult(
            id: UUID(),
            hostID: UUID(),
            address: "example.com",
            method: .tcp,
            port: 443,
            timestamp: Date(timeIntervalSince1970: 5_000),
            latency: .milliseconds(15),
            failureReason: nil
        )
        let record = PingSampleRecordMapper.record(from: sample)
        record[PingScopeCloudKitModel.PingSampleField.latitude] = 91 as CKRecordValue
        record[PingScopeCloudKitModel.PingSampleField.longitude] = -122 as CKRecordValue
        record[PingScopeCloudKitModel.PingSampleField.horizontalAccuracy] = -1 as CKRecordValue

        let decoded = try XCTUnwrap(PingSampleRecordMapper.pingResult(from: record))

        XCTAssertEqual(decoded.id, sample.id)
        XCTAssertEqual(decoded.hostID, sample.hostID)
        XCTAssertEqual(decoded.latency, sample.latency)
        XCTAssertNil(decoded.location)
    }

    func testPingSampleDecodeRejectsPartialRecordMissingCoreFields() throws {
        let id = UUID()
        let hostID = UUID()
        let timestamp = Date(timeIntervalSince1970: 6_000)
        let record = CKRecord(
            recordType: PingScopeCloudKitModel.RecordType.pingSample,
            recordID: CKRecord.ID(recordName: id.uuidString, zoneID: PingScopeCloudKitModel.zoneID)
        )
        record[PingScopeCloudKitModel.PingSampleField.hostID] = hostID.uuidString as CKRecordValue
        record[PingScopeCloudKitModel.PingSampleField.timestamp] = timestamp as CKRecordValue

        // Missing address/method (core fields every writer emits): reject
        // instead of fabricating a TCP sample at an empty address.
        XCTAssertNil(PingSampleRecordMapper.pingResult(from: record))

        record[PingScopeCloudKitModel.PingSampleField.address] = "example.com" as CKRecordValue
        XCTAssertNil(PingSampleRecordMapper.pingResult(from: record), "a missing method must be rejected independently")
        record[PingScopeCloudKitModel.PingSampleField.method] = PingMethod.tcp.rawValue as CKRecordValue
        record[PingScopeCloudKitModel.PingSampleField.address] = nil
        XCTAssertNil(PingSampleRecordMapper.pingResult(from: record), "a missing address must be rejected independently")
        record[PingScopeCloudKitModel.PingSampleField.address] = "example.com" as CKRecordValue
        let decoded = try XCTUnwrap(PingSampleRecordMapper.pingResult(from: record))

        XCTAssertEqual(decoded.id, id)
        XCTAssertEqual(decoded.hostID, hostID)
        XCTAssertEqual(decoded.timestamp, timestamp)
        XCTAssertEqual(decoded.address, "example.com")
        XCTAssertEqual(decoded.method, .tcp)
        XCTAssertNil(decoded.port)
        XCTAssertNil(decoded.latency)
        XCTAssertNil(decoded.failureReason)
        XCTAssertEqual(decoded.metadata, ProbeMetadata())
        XCTAssertNil(decoded.location)
        XCTAssertNil(decoded.networkInterface)
        XCTAssertNil(decoded.networkName)
        XCTAssertFalse(decoded.isVPN)
    }

    func testPingSampleDecodeKeepsSamplesWithUnknownEnumValues() throws {
        let id = UUID()
        let record = CKRecord(
            recordType: PingScopeCloudKitModel.RecordType.pingSample,
            recordID: CKRecord.ID(recordName: id.uuidString, zoneID: PingScopeCloudKitModel.zoneID)
        )
        record[PingScopeCloudKitModel.PingSampleField.hostID] = UUID().uuidString as CKRecordValue
        record[PingScopeCloudKitModel.PingSampleField.timestamp] = Date(timeIntervalSince1970: 6_000) as CKRecordValue
        record[PingScopeCloudKitModel.PingSampleField.address] = "example.com" as CKRecordValue
        record[PingScopeCloudKitModel.PingSampleField.method] = "carrier-pigeon" as CKRecordValue
        record[PingScopeCloudKitModel.PingSampleField.failureReason] = "exploded" as CKRecordValue
        let decoded = try XCTUnwrap(
            PingSampleRecordMapper.pingResult(from: record),
            "a newer build's unknown method/failure reason must not drop the fetched sample"
        )
        XCTAssertEqual(decoded.method, .tcp)
        XCTAssertEqual(decoded.preservedForeignMethodRawValue, "carrier-pigeon")
        XCTAssertEqual(decoded.methodRawValue, "carrier-pigeon")
        XCTAssertEqual(decoded.failureReason, .unknown)
        XCTAssertEqual(decoded.preservedForeignFailureReasonRawValue, "exploded")
        XCTAssertEqual(decoded.failureReasonRawValue, "exploded")
        XCTAssertFalse(decoded.isSuccess, "an unknown failure reason must stay a failure, not become a success")
        let reencoded = PingSampleRecordMapper.record(from: decoded)
        XCTAssertEqual(
            reencoded[PingScopeCloudKitModel.PingSampleField.method] as? String,
            "carrier-pigeon",
            "re-uploading a fetched sample must preserve the newer build's raw method"
        )
        XCTAssertEqual(
            reencoded[PingScopeCloudKitModel.PingSampleField.failureReason] as? String,
            "exploded",
            "re-uploading a fetched sample must preserve the newer build's raw failure reason"
        )
    }

    func testPingSampleDecodeRejectsMissingRequiredFields() {
        let id = UUID()
        let record = CKRecord(
            recordType: PingScopeCloudKitModel.RecordType.pingSample,
            recordID: CKRecord.ID(recordName: id.uuidString, zoneID: PingScopeCloudKitModel.zoneID)
        )
        record[PingScopeCloudKitModel.PingSampleField.timestamp] = Date() as CKRecordValue
        XCTAssertNil(PingSampleRecordMapper.pingResult(from: record))

        record[PingScopeCloudKitModel.PingSampleField.hostID] = UUID().uuidString as CKRecordValue
        record[PingScopeCloudKitModel.PingSampleField.timestamp] = nil
        XCTAssertNil(PingSampleRecordMapper.pingResult(from: record))
    }

    func testMonitoredHostRoundTripsConfigAndModifiedDate() throws {
        let host = HostConfig(
            id: UUID(uuidString: "33333333-3333-3333-3333-333333333333")!,
            displayName: "ISP edge",
            address: "192.0.2.1",
            tier: .ispEdge,
            method: .udp,
            port: 53,
            interval: .milliseconds(750),
            timeout: .milliseconds(1_250),
            thresholds: LatencyThresholds(degradedMilliseconds: 83.5, downAfterFailures: 4),
            isEnabled: false,
            notifications: .enabled
        )
        let modifiedAt = Date(timeIntervalSince1970: 1_750_123_456.5)

        let record = try MonitoredHostRecordMapper.record(from: host, modifiedAt: modifiedAt)
        let decoded = try XCTUnwrap(MonitoredHostRecordMapper.monitoredHost(from: record))

        XCTAssertEqual(record.recordID.recordName, host.id.uuidString)
        XCTAssertEqual(record.recordID.zoneID, PingScopeCloudKitModel.zoneID)
        XCTAssertEqual(decoded.config, host)
        XCTAssertEqual(decoded.modifiedAt, modifiedAt)
    }

    func testMonitoredHostDecodeRejectsMalformedRecords() throws {
        let id = UUID()
        let record = CKRecord(
            recordType: PingScopeCloudKitModel.RecordType.monitoredHost,
            recordID: CKRecord.ID(recordName: id.uuidString, zoneID: PingScopeCloudKitModel.zoneID)
        )
        record[PingScopeCloudKitModel.MonitoredHostField.configJSON] = Data("not json".utf8) as CKRecordValue
        record[PingScopeCloudKitModel.MonitoredHostField.modifiedAt] = Date() as CKRecordValue
        XCTAssertNil(MonitoredHostRecordMapper.monitoredHost(from: record))

        record[PingScopeCloudKitModel.MonitoredHostField.configJSON] = try JSONEncoder().encode(
            HostConfig(id: UUID(), displayName: "Wrong ID", address: "example.com")
        ) as CKRecordValue
        XCTAssertNil(MonitoredHostRecordMapper.monitoredHost(from: record))
    }

    func testMonitoredHostMapperSanitizesNaNThresholdSafely() throws {
        let host = HostConfig(
            displayName: "Legacy thresholds",
            address: "example.com",
            thresholds: LatencyThresholds(degradedMilliseconds: .nan, downAfterFailures: 3)
        )

        let record = try MonitoredHostRecordMapper.record(from: host, modifiedAt: .now)
        let decoded = try XCTUnwrap(MonitoredHostRecordMapper.monitoredHost(from: record))
        XCTAssertEqual(
            decoded.config.thresholds.degradedMilliseconds,
            LatencyThresholds.defaults.degradedMilliseconds
        )
        XCTAssertEqual(decoded.config.thresholds.downAfterFailures, 3)
    }

    func testMonitoredHostDecodeSanitizesRemoteConfigBeforeApplication() throws {
        let host = HostConfig(
            displayName: "  Remote host  ",
            address: "  example.com  ",
            interval: .milliseconds(1),
            timeout: .seconds(120),
            thresholds: LatencyThresholds(degradedMilliseconds: -5, downAfterFailures: 0)
        )

        let record = try MonitoredHostRecordMapper.record(from: host, modifiedAt: .now)
        let decoded = try XCTUnwrap(MonitoredHostRecordMapper.monitoredHost(from: record))

        XCTAssertEqual(decoded.config.displayName, "Remote host")
        XCTAssertEqual(decoded.config.address, "example.com")
        XCTAssertEqual(decoded.config.interval, .milliseconds(250))
        XCTAssertEqual(decoded.config.timeout, .seconds(60))
        XCTAssertEqual(decoded.config.thresholds.degradedMilliseconds, 1)
        XCTAssertEqual(decoded.config.thresholds.downAfterFailures, 1)
    }

    func testMonitoredHostDecodeRejectsRemoteConfigThatCannotBeSanitized() throws {
        let host = HostConfig(displayName: "   ", address: "example.com")
        let record = try MonitoredHostRecordMapper.record(from: host, modifiedAt: .now)

        XCTAssertNil(MonitoredHostRecordMapper.monitoredHost(from: record))
    }
}
