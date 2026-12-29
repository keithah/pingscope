import CloudKit
import Foundation
import PingScopeCore

/// Additive JSON keys let older clients decode the same ProbeMetadata and
/// avoid requiring a new field on production CloudKit record types.
private struct CloudSampleMetadata: Codable {
    let note: String?
    let starlink: StarlinkTelemetry?
    let failureReasonDetail: String?

    init(_ metadata: ProbeMetadata, failureReasonDetail: String? = nil) {
        note = metadata.note
        starlink = metadata.starlink
        self.failureReasonDetail = failureReasonDetail
    }

    var metadata: ProbeMetadata { ProbeMetadata(note: note, starlink: starlink) }
}

final class PingSampleRecordCodingContext: @unchecked Sendable {
    private let lock = NSLock()
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    init() {
        encoder = JSONEncoder()
        encoder.nonConformingFloatEncodingStrategy = .convertToString(
            positiveInfinity: "+Infinity",
            negativeInfinity: "-Infinity",
            nan: "NaN"
        )
        decoder = JSONDecoder()
        decoder.nonConformingFloatDecodingStrategy = .convertFromString(
            positiveInfinity: "+Infinity",
            negativeInfinity: "-Infinity",
            nan: "NaN"
        )
    }

    fileprivate func encode(_ metadata: CloudSampleMetadata) throws -> Data {
        try lock.withLock { try encoder.encode(metadata) }
    }

    fileprivate func decode(_ type: CloudSampleMetadata.Type, from data: Data) throws -> CloudSampleMetadata {
        try lock.withLock { try decoder.decode(type, from: data) }
    }
}

public enum PingSampleRecordMapper {
    // These encodings intentionally match SQLiteHistoryStore: enum raw strings,
    // Int64 ports and booleans, Double milliseconds, enum raw strings, and JSON
    // text for structured metadata keep CloudKit and SQLite encodings stable.
    private static let maximumLatencyMilliseconds = 3_600_000.0

    public static func record(
        from result: PingResult,
        zoneID: CKRecordZone.ID = PingScopeCloudKitModel.zoneID
    ) -> CKRecord {
        record(from: result, zoneID: zoneID, codingContext: PingSampleRecordCodingContext())
    }

    static func record(
        from result: PingResult,
        zoneID: CKRecordZone.ID = PingScopeCloudKitModel.zoneID,
        codingContext: PingSampleRecordCodingContext
    ) -> CKRecord {
        let record = CKRecord(
            recordType: PingScopeCloudKitModel.RecordType.pingSample,
            recordID: CKRecord.ID(recordName: result.id.uuidString, zoneID: zoneID)
        )
        let fields = PingScopeCloudKitModel.PingSampleField.self
        record[fields.hostID] = result.hostID.uuidString as CKRecordValue
        record[fields.address] = result.address as CKRecordValue
        record[fields.method] = result.methodRawValue as CKRecordValue
        if let port = result.port {
            record[fields.port] = Int64(port) as CKRecordValue
        }
        record[fields.timestamp] = result.timestamp as CKRecordValue
        if let latency = result.latency {
            record[fields.latencyMilliseconds] = latency.milliseconds as CKRecordValue
        }
        if let failureReason = result.failureReasonWireRawValue {
            record[fields.failureReason] = failureReason as CKRecordValue
        }
        let detail = result.failureReasonRawValue != result.failureReasonWireRawValue
            ? result.failureReasonRawValue : nil
        if let note = result.metadata.note {
            record[fields.metadataNote] = note as CKRecordValue
        }
        if result.metadata.starlink != nil || detail != nil,
           let data = try? codingContext.encode(CloudSampleMetadata(result.metadata, failureReasonDetail: detail)),
           let json = String(data: data, encoding: .utf8) {
            record[fields.metadataJSON] = json as CKRecordValue
        }
        if let networkInterface = result.networkInterface {
            record[fields.networkInterfaceTop] = networkInterface as CKRecordValue
        }
        if let networkName = result.networkName {
            record[fields.networkNameTop] = networkName as CKRecordValue
        }
        record[fields.isVPN] = Int64(result.isVPN ? 1 : 0) as CKRecordValue
        if let location = result.location {
            record[fields.latitude] = location.latitude as CKRecordValue
            record[fields.longitude] = location.longitude as CKRecordValue
            if let horizontalAccuracy = location.horizontalAccuracy {
                record[fields.horizontalAccuracy] = horizontalAccuracy as CKRecordValue
            }
            if let networkName = location.networkName {
                record[fields.networkName] = networkName as CKRecordValue
            }
            if let networkInterface = location.networkInterface {
                record[fields.networkInterface] = networkInterface as CKRecordValue
            }
        }
        return record
    }

    public static func pingResult(from record: CKRecord) -> PingResult? {
        pingResult(from: record, codingContext: PingSampleRecordCodingContext())
    }

    static func pingResult(
        from record: CKRecord,
        codingContext: PingSampleRecordCodingContext
    ) -> PingResult? {
        guard record.recordType == PingScopeCloudKitModel.RecordType.pingSample,
              let id = UUID(uuidString: record.recordID.recordName) else {
            return nil
        }

        let fields = PingScopeCloudKitModel.PingSampleField.self
        guard let hostIDText = record[fields.hostID] as? String,
              let hostID = UUID(uuidString: hostIDText),
              let timestamp = record[fields.timestamp] as? Date else {
            return nil
        }

        // Core fields every writer emits: a missing/typed-corrupt address or
        // method means a malformed record. Unknown enum raw strings (written
        // by a newer build) are NOT dropped: fetched-changes are acknowledged
        // after apply, so dropping loses the sample for good. An unknown
        // method falls back to `.tcp` for local labeling (CloudKit keeps the
        // host's foreign method via MonitoredHostRecordMapper); an unknown
        // failure reason maps to `.unknown`, keeping the sample a failure.
        guard let address = record[fields.address] as? String,
              let methodText = record[fields.method] as? String else {
            return nil
        }
        let method = PingMethod(rawValue: methodText) ?? .tcp
        let preservedMethodRaw = PingMethod(rawValue: methodText) == nil ? methodText : nil
        let port = uint16(from: record[fields.port])
        let latency = latency(from: record[fields.latencyMilliseconds])
        let payload = metadata(from: record, codingContext: codingContext)
        // Also accept records that carry a standalone detail from newer peers.
        let reasonText = payload.failureReasonDetail
            ?? record[fields.failureReasonDetail] as? String
            ?? record[fields.failureReason] as? String
        let failureReason = reasonText.map { FailureReason(rawValue: $0) ?? .unknown }
        let preservedFailureReasonRaw = reasonText.flatMap { FailureReason(rawValue: $0) == nil ? $0 : nil }
        let location = location(from: record)

        return PingResult(
            id: id,
            hostID: hostID,
            address: address,
            method: method,
            port: port,
            timestamp: timestamp,
            latency: latency,
            failureReason: failureReason,
            metadata: payload.metadata,
            location: location,
            networkInterface: record[fields.networkInterfaceTop] as? String,
            networkName: record[fields.networkNameTop] as? String,
            isVPN: (record[fields.isVPN] as? NSNumber)?.boolValue ?? false,
            preservedForeignMethodRawValue: preservedMethodRaw,
            preservedForeignFailureReasonRawValue: preservedFailureReasonRaw
        )
    }

    private static func uint16(from value: CKRecordValue?) -> UInt16? {
        guard let number = value as? NSNumber else { return nil }
        let rawValue = number.int64Value
        guard rawValue >= 0, rawValue <= Int64(UInt16.max) else { return nil }
        return UInt16(rawValue)
    }

    private static func latency(from value: CKRecordValue?) -> Duration? {
        guard let number = value as? NSNumber else { return nil }
        let milliseconds = number.doubleValue
        guard milliseconds.isFinite,
              milliseconds >= 0,
              milliseconds <= maximumLatencyMilliseconds else { return nil }
        return .milliseconds(milliseconds)
    }

    private static func metadata(
        from record: CKRecord,
        codingContext: PingSampleRecordCodingContext
    ) -> CloudSampleMetadata {
        let fields = PingScopeCloudKitModel.PingSampleField.self
        let note = record[fields.metadataNote] as? String
        if let json = record[fields.metadataJSON] as? String,
           let data = json.data(using: .utf8),
           let metadata = try? codingContext.decode(CloudSampleMetadata.self, from: data) {
            return metadata
        }
        if let data = record[fields.metadataJSON] as? Data,
           let metadata = try? codingContext.decode(CloudSampleMetadata.self, from: data) {
            return metadata
        }
        return CloudSampleMetadata(ProbeMetadata(note: note))
    }

    private static func location(from record: CKRecord) -> SampleLocation? {
        let fields = PingScopeCloudKitModel.PingSampleField.self
        guard let latitude = (record[fields.latitude] as? NSNumber)?.doubleValue,
              let longitude = (record[fields.longitude] as? NSNumber)?.doubleValue else {
            return nil
        }
        let horizontalAccuracy = (record[fields.horizontalAccuracy] as? NSNumber)?.doubleValue
        return SampleLocation(
            latitude: latitude,
            longitude: longitude,
            horizontalAccuracy: horizontalAccuracy,
            networkName: record[fields.networkName] as? String,
            networkInterface: record[fields.networkInterface] as? String
        )
    }
}
