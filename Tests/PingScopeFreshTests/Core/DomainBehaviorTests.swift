import XCTest
import CoreGraphics
@testable import PingScopeCore

final class DomainBehaviorTests: XCTestCase {
    func testHostConfigRoundTripPreservesOptionalDisplayColorAndLegacyDefaultsAutomatic() throws {
        let legacyHost = HostConfig(
            id: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!,
            displayName: "DNS",
            address: "1.1.1.1"
        )
        var coloredObject = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(legacyHost)) as? [String: Any])
        coloredObject["displayColor"] = ["red": 0.2, "green": 0.4, "blue": 0.8]
        let coloredJSON = try JSONSerialization.data(withJSONObject: coloredObject)
        let coloredHost = try JSONDecoder().decode(HostConfig.self, from: coloredJSON)
        let reencodedColoredObject = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(coloredHost)) as? [String: Any])

        XCTAssertNotNil(reencodedColoredObject["displayColor"])

        let decodedLegacyHost = try JSONDecoder().decode(HostConfig.self, from: JSONEncoder().encode(legacyHost))
        let legacyObject = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(decodedLegacyHost)) as? [String: Any])

        XCTAssertNil(legacyObject["displayColor"])
    }

    func testHostConfigPreservesForeignEnumValuesVerbatimAcrossReencodeAndSave() throws {
        let host = HostConfig(displayName: "Future Host", address: "future.example")
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(host)) as? [String: Any])
        object["method"] = "quic"
        object["tier"] = "satellite"
        object["notifications"] = "digest"
        object.removeValue(forKey: "port")

        let decoded = try JSONDecoder().decode(
            HostConfig.self,
            from: JSONSerialization.data(withJSONObject: object)
        )

        // Retained for display and storage, without executing a fallback protocol.
        XCTAssertEqual(decoded.method, .tcp)
        XCTAssertNil(decoded.tier)
        XCTAssertEqual(decoded.notifications, .inherit)
        XCTAssertNotNil(decoded.sanitizedForStorage())
        let localTCP = HostConfig(
            id: decoded.id,
            displayName: decoded.displayName,
            address: decoded.address,
            method: .tcp,
            port: decoded.port
        )
        XCTAssertFalse(decoded.isMeasurementSupported)
        XCTAssertTrue(localTCP.isMeasurementSupported)
        XCTAssertFalse(
            decoded.hasSameProbeConfiguration(as: localTCP),
            "switching between a supported hosted method and a foreign one must restart probing"
        )
        let presentationUpdated = localTCP.applyingPresentationMetadata(from: decoded)
        XCTAssertEqual(presentationUpdated.preservedForeignTierRawValue, "satellite")
        XCTAssertEqual(presentationUpdated.preservedForeignNotificationsRawValue, "digest")
        let presentationEncoded = try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(presentationUpdated)) as? [String: Any]
        )
        XCTAssertEqual(presentationEncoded["tier"] as? String, "satellite")
        XCTAssertEqual(presentationEncoded["notifications"] as? String, "digest")

        let reencoded = try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(decoded)) as? [String: Any]
        )
        XCTAssertEqual(reencoded["method"] as? String, "quic")
        XCTAssertEqual(reencoded["tier"] as? String, "satellite")
        XCTAssertEqual(reencoded["notifications"] as? String, "digest")
        XCTAssertNil(reencoded["port"])

        let sanitized = try XCTUnwrap(decoded.sanitizedForStorage())
        let sanitizedObject = try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(sanitized)) as? [String: Any]
        )
        XCTAssertEqual(sanitizedObject["method"] as? String, "quic")
        XCTAssertEqual(sanitizedObject["tier"] as? String, "satellite")
        XCTAssertEqual(sanitizedObject["notifications"] as? String, "digest")
    }

    func testPresentationMetadataCopiesIncomingForeignValuesIntoExportedHost() throws {
        let known = HostConfig(
            displayName: "Current", address: "future.example", tier: .upstream, notifications: .muted
        )
        var fallback = known
        fallback.tier = nil
        fallback.notifications = .inherit
        let previousForeign = try hostWithForeignPresentationValues(
            known, tier: "satellite-v1", notifications: "digest-v1"
        )
        var incoming = try hostWithForeignPresentationValues(
            known, tier: "satellite-v2", notifications: "digest-v2"
        )
        incoming.displayName = "Updated"

        for current in [known, fallback, previousForeign] {
            XCTAssertTrue(current.hasSameProbeConfiguration(as: incoming))
            let updated = current.applyingPresentationMetadata(from: incoming)
            let export = try HistoryExporter.data(samples: [], host: updated, format: .json)
            let document = try XCTUnwrap(JSONSerialization.jsonObject(with: export) as? [String: Any])
            let exportedHost = try XCTUnwrap(document["host"] as? [String: Any])

            XCTAssertEqual(exportedHost["tier"] as? String, "satellite-v2")
            XCTAssertEqual(exportedHost["notifications"] as? String, "digest-v2")
            XCTAssertEqual(updated.displayName, incoming.displayName)
            XCTAssertEqual(updated.id, current.id)
            XCTAssertTrue(updated.hasSameProbeConfiguration(as: current))
        }
    }

    func testPresentationMetadataPreservesForeignValuesWhenIncomingCopyHasOnlyCoercedFallbacks() throws {
        let foreign = try hostWithForeignPresentationValues(
            HostConfig(displayName: "Future", address: "future.example"),
            tier: "satellite", notifications: "digest"
        )
        var coerced = foreign
        coerced.displayName = "Renamed"
        coerced.tier = nil
        coerced.notifications = .inherit
        var expected = foreign
        expected.displayName = coerced.displayName

        let updated = foreign.applyingPresentationMetadata(from: coerced)

        XCTAssertEqual(updated, expected, "a cosmetic update cannot erase existing foreign values with their fallback representations")
    }

    func testPresentationMetadataAcceptsDifferentKnownTierAndNotificationPolicy() throws {
        let foreign = try hostWithForeignPresentationValues(
            HostConfig(displayName: "Future", address: "future.example"),
            tier: "satellite", notifications: "digest"
        )
        var incoming = foreign
        incoming.tier = .upstream
        incoming.notifications = .muted

        let updated = foreign.applyingPresentationMetadata(from: incoming)

        XCTAssertEqual(updated, incoming, "a changed known value must replace the preserved foreign value")
    }

    func testHostConfigRejectsMalformedPresentFieldsInsteadOfRewritingDefaults() throws {
        let host = HostConfig(displayName: "DNS", address: "1.1.1.1")
        let malformed: [String: Any] = [
            "method": 123,
            "tier": 42,
            "port": "443",
            "isEnabled": "yes",
            "thresholds": "oops",
            "notifications": 5
        ]

        for (key, value) in malformed {
            var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(host)) as? [String: Any])
            object[key] = value
            let data = try JSONSerialization.data(withJSONObject: object)
            XCTAssertThrowsError(
                try JSONDecoder().decode(HostConfig.self, from: data),
                "a malformed present \(key) must be rejected, not silently defaulted"
            )
        }
    }

    func testForeignMethodIsDistinctFromKnownFallbackProbeConfiguration() throws {
        let known = HostConfig(displayName: "Future Host", address: "future.example")
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(known)) as? [String: Any])
        object["method"] = "quic"
        object["tier"] = "satellite"
        object["notifications"] = "digest"
        let foreign = try JSONDecoder().decode(HostConfig.self, from: JSONSerialization.data(withJSONObject: object))

        XCTAssertTrue(known.hasSupportedMethod)
        XCTAssertFalse(foreign.hasSupportedMethod)
        XCTAssertTrue(foreign.isEnabled, "unsupported methods remain enabled in persisted configuration")
        XCTAssertFalse(known.hasSameProbeConfiguration(as: foreign))
        XCTAssertFalse(foreign.hasSameProbeConfiguration(as: known))

        for flavor in [BuildFlavor.developerID, .appStore] {
            let normalized = flavor.normalizedHost(foreign)
            let encoded = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(normalized)) as? [String: Any])
            XCTAssertFalse(normalized.hasSupportedMethod)
            XCTAssertEqual(encoded["method"] as? String, "quic")
            XCTAssertEqual(encoded["tier"] as? String, "satellite")
            XCTAssertEqual(encoded["notifications"] as? String, "digest")
        }
    }

    func testHostConfigDefaultsAbsentLegacyFields() throws {
        let host = HostConfig(displayName: "DNS", address: "1.1.1.1")
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(host)) as? [String: Any])
        for key in ["tier", "port", "interval", "timeout", "thresholds", "isEnabled", "notifications"] {
            object.removeValue(forKey: key)
        }

        let decoded = try JSONDecoder().decode(
            HostConfig.self,
            from: JSONSerialization.data(withJSONObject: object)
        )

        XCTAssertNil(decoded.tier)
        XCTAssertEqual(decoded.method, .tcp)
        XCTAssertNil(decoded.port)
        XCTAssertEqual(decoded.interval, host.interval)
        XCTAssertEqual(decoded.timeout, .seconds(2))
        XCTAssertEqual(decoded.thresholds, .defaults)
        XCTAssertTrue(decoded.isEnabled)
        XCTAssertEqual(decoded.notifications, .inherit)
    }

    func testHostConfigRejectsMissingMethodInsteadOfCoercingToTCP() throws {
        let host = HostConfig(id: UUID(), displayName: "DNS", address: "1.1.1.1", method: .udp, port: 53)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(host)) as? [String: Any])
        object.removeValue(forKey: "method")

        XCTAssertThrowsError(
            try JSONDecoder().decode(
                HostConfig.self,
                from: JSONSerialization.data(withJSONObject: object)
            ),
            "a truncated host blob without method must not become a normal TCP host"
        )
    }

    func testPingResultWithHostMetadataPreservesForeignMethodRawValue() throws {
        let future = HostConfig(id: UUID(), displayName: "Future", address: "future.example", method: .tcp, port: 443)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(future)) as? [String: Any])
        object["method"] = "quic"
        let foreign = try JSONDecoder().decode(
            HostConfig.self,
            from: JSONSerialization.data(withJSONObject: object)
        )
        let result = PingResult.failure(hostID: foreign.id, reason: .unsupportedMethod)
            .withHostMetadata(from: foreign)
        XCTAssertEqual(result.method, .tcp)
        XCTAssertEqual(result.methodRawValue, "quic")
        XCTAssertEqual(result.preservedForeignMethodRawValue, "quic")
    }

    func testUnsupportedHostSampleKeepsHostForeignMethodRawValue() throws {
        let future = HostConfig(id: UUID(), displayName: "Future", address: "future.example")
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(future)) as? [String: Any])
        object["method"] = "quic"
        let foreign = try JSONDecoder().decode(
            HostConfig.self,
            from: JSONSerialization.data(withJSONObject: object)
        )
        let sample = PingResult.failure(hostID: foreign.id, reason: .unsupportedMethod)
            .withHostMetadata(from: foreign)
        XCTAssertEqual(sample.method, .tcp)
        XCTAssertEqual(sample.methodRawValue, "quic")
        XCTAssertEqual(sample.preservedForeignMethodRawValue, "quic")
    }

    func testSampleSeriesDecodingClampsOversizedLegacyCapacity() throws {
        let series = SampleSeries(hostID: UUID())
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(series)) as? [String: Any])
        object["capacity"] = BoundedBuffer<PingResult>.maximumDecodedCapacity + 1

        let decoded = try JSONDecoder().decode(
            SampleSeries.self,
            from: JSONSerialization.data(withJSONObject: object)
        )
        XCTAssertEqual(decoded.capacity, BoundedBuffer<PingResult>.maximumDecodedCapacity)
    }

    func testSampleSeriesRuntimeCapacityIsClampedToDecodableBound() throws {
        let maximum = BoundedBuffer<PingResult>.maximumDecodedCapacity
        var series = SampleSeries(hostID: UUID(), capacity: maximum + 100)
        XCTAssertEqual(series.capacity, maximum)
        series.capacity = maximum + 500
        XCTAssertEqual(series.capacity, maximum)
        var decoded = try JSONDecoder().decode(SampleSeries.self, from: JSONEncoder().encode(series))
        XCTAssertEqual(decoded.capacity, maximum)
        decoded.capacity = maximum + 1
        XCTAssertEqual(decoded.capacity, maximum)
    }

    func testHostConfigRetainsInvalidDisplayColorWithoutTreatingItAsUsable() throws {
        let host = HostConfig(displayName: "DNS", address: "1.1.1.1")
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(host)) as? [String: Any])
        object["displayColor"] = ["red": -0.1, "green": 0.4, "blue": 1.2]

        let decoded = try JSONDecoder().decode(HostConfig.self, from: JSONSerialization.data(withJSONObject: object))

        XCTAssertEqual(decoded.displayColor, HostDisplayColor(red: -0.1, green: 0.4, blue: 1.2))
        XCTAssertNil(decoded.displayColor?.validatedComponents)
    }

    func testHostConfigDecodesMalformedDisplayColorAsAutomatic() throws {
        let host = HostConfig(displayName: "DNS", address: "1.1.1.1")
        let malformedColors: [[String: Any]] = [
            ["red": "not-a-number", "green": 0.4, "blue": 0.8],
            ["red": 0.2, "green": 0.4]
        ]

        for malformedColor in malformedColors {
            var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(host)) as? [String: Any])
            object["displayColor"] = malformedColor

            let decoded = try JSONDecoder().decode(HostConfig.self, from: JSONSerialization.data(withJSONObject: object))

            XCTAssertEqual(decoded, host)
            XCTAssertNil(decoded.displayColor)
        }
    }

    func testHostDisplayColorEditorBindingConvertsToOpaqueClippedSRGBAndPreservesIdentity() throws {
        let hostID = UUID()
        var editor = HostDisplayColorEditorBinding(hostID: hostID, displayColor: nil)
        let extendedSRGB = try XCTUnwrap(CGColorSpace(name: CGColorSpace.extendedSRGB))
        let translucentWideValue = try XCTUnwrap(CGColor(
            colorSpace: extendedSRGB,
            components: [1.25, -0.2, 0.5, 0.15]
        ))

        XCTAssertTrue(editor.selectOpaqueSRGB(translucentWideValue))

        XCTAssertEqual(editor.hostID, hostID)
        XCTAssertEqual(editor.displayColor, HostDisplayColor(red: 1, green: 0, blue: 0.5))
        XCTAssertEqual(editor.preview, .custom(HostDisplayColor(red: 1, green: 0, blue: 0.5)))
    }

    func testHostDisplayColorEditorBindingAutomaticResetAndCallbacks() {
        let original = HostDisplayColor(red: 0.1, green: 0.2, blue: 0.3)
        var editor = HostDisplayColorEditorBinding(hostID: UUID(), displayColor: original)
        var savedColor: HostDisplayColor?
        var didCancel = false

        editor.useAutomatic()
        editor.save { savedColor = $0 }
        editor.cancel { didCancel = true }

        XCTAssertNil(editor.displayColor)
        XCTAssertNil(savedColor)
        XCTAssertTrue(didCancel)
        if case .automatic = editor.preview {} else { XCTFail("automatic reset must use stable-ID preview") }
    }

    func testAppendOnlySequenceFingerprintRetainsCountAndBoundaryIDs() throws {
        let hostID = UUID()
        let first = PingResult.success(hostID: hostID, latency: .milliseconds(10))
        let middle = PingResult.success(hostID: hostID, latency: .milliseconds(20))
        let last = PingResult.success(hostID: hostID, latency: .milliseconds(30))

        let fingerprint = AppendOnlySequenceFingerprint(samples: [first, middle, last])

        XCTAssertEqual(fingerprint.count, 3)
        XCTAssertEqual(fingerprint.first, first.id)
        XCTAssertEqual(fingerprint.last, last.id)
    }

    func testBoundedMemoReturnsHitsWithoutRebuildingAndEvictsLeastRecentlyUsedEntry() {
        var memo = BoundedMemo<String, Int>(capacity: 2)
        var buildCount = 0
        func build(_ value: Int) -> Int {
            buildCount += 1
            return value
        }

        XCTAssertEqual(memo.resolve("a") { build(1) }, 1)
        XCTAssertEqual(memo.resolve("b") { build(2) }, 2)
        XCTAssertEqual(memo.resolve("a") { build(10) }, 1)
        XCTAssertEqual(buildCount, 2, "a cache hit must not rebuild its value")

        XCTAssertEqual(memo.resolve("c") { build(3) }, 3)
        XCTAssertEqual(memo.resolve("b") { build(20) }, 20)
        XCTAssertEqual(buildCount, 4, "b must be evicted after a is promoted and c is inserted")
        XCTAssertEqual(memo.count, 2)
    }

    func testPingResultNetworkFieldsDefaultAndDecodeLegacyJSON() throws {
        let original = PingResult.success(hostID: UUID(), latency: .milliseconds(12))

        XCTAssertNil(original.networkInterface)
        XCTAssertNil(original.networkName)
        XCTAssertFalse(original.isVPN)

        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(original)) as? [String: Any])
        object.removeValue(forKey: "networkInterface")
        object.removeValue(forKey: "networkName")
        object.removeValue(forKey: "isVPN")

        let decoded = try JSONDecoder().decode(PingResult.self, from: JSONSerialization.data(withJSONObject: object))

        XCTAssertNil(decoded.networkInterface)
        XCTAssertNil(decoded.networkName)
        XCTAssertFalse(decoded.isVPN)
    }

    func testPingResultInitializersFactoriesAndMetadataCopyCarryNetworkFields() {
        let host = HostConfig(displayName: "Example", address: "example.com", method: .https)
        let direct = PingResult(
            hostID: host.id,
            latency: .milliseconds(8),
            failureReason: nil,
            networkInterface: " WiFi ",
            networkName: "Office Wi-Fi",
            isVPN: true
        )
        let success = PingResult.success(
            hostID: host.id,
            latency: .milliseconds(9),
            networkInterface: "cellular",
            networkName: "Cellular · 5G",
            isVPN: false
        )
        let failure = PingResult.failure(
            hostID: host.id,
            reason: .timeout,
            networkInterface: "wired",
            networkName: "Wired",
            isVPN: true
        )

        XCTAssertEqual(direct.networkInterface, "wifi")
        XCTAssertEqual(direct.networkName, "Office Wi-Fi")
        XCTAssertTrue(direct.isVPN)
        XCTAssertEqual(success.networkInterface, "cellular")
        XCTAssertEqual(success.networkName, "Cellular · 5G")
        XCTAssertFalse(success.isVPN)
        XCTAssertEqual(failure.networkInterface, "wired")
        XCTAssertEqual(failure.networkName, "Wired")
        XCTAssertTrue(failure.isVPN)
        XCTAssertEqual(direct.withHostMetadata(from: host).networkInterface, "wifi")
        XCTAssertEqual(direct.withHostMetadata(from: host).networkName, "Office Wi-Fi")
        XCTAssertTrue(direct.withHostMetadata(from: host).isVPN)
    }

    func testSampleLocationAcceptsValidCoordinatesAndNormalizesInterface() throws {
        let location = try XCTUnwrap(SampleLocation(
            latitude: 37.3349,
            longitude: -122.0090,
            horizontalAccuracy: 12.5,
            networkName: "Office Wi-Fi",
            networkInterface: " WiFi "
        ))

        XCTAssertEqual(location.latitude, 37.3349)
        XCTAssertEqual(location.longitude, -122.0090)
        XCTAssertEqual(location.horizontalAccuracy, 12.5)
        XCTAssertEqual(location.networkName, "Office Wi-Fi")
        XCTAssertEqual(location.networkInterface, "wifi")
    }

    func testSampleLocationRejectsInvalidCoordinates() {
        XCTAssertNil(SampleLocation(latitude: .nan, longitude: 0))
        XCTAssertNil(SampleLocation(latitude: 0, longitude: .infinity))
        XCTAssertNil(SampleLocation(latitude: 90.0001, longitude: 0))
        XCTAssertNil(SampleLocation(latitude: 0, longitude: -180.0001))
    }

    func testSampleLocationDropsInvalidAccuracyAndNormalizesUnknownInterface() throws {
        let negative = try XCTUnwrap(SampleLocation(
            latitude: -90,
            longitude: 180,
            horizontalAccuracy: -1,
            networkInterface: "satellite"
        ))
        let nonfinite = try XCTUnwrap(SampleLocation(
            latitude: 0,
            longitude: 0,
            horizontalAccuracy: .infinity
        ))

        XCTAssertNil(negative.horizontalAccuracy)
        XCTAssertEqual(negative.networkInterface, "other")
        XCTAssertNil(nonfinite.horizontalAccuracy)
    }

    func testSampleLocationDecodingUsesValidationAndNormalization() throws {
        let data = try JSONSerialization.data(withJSONObject: [
            "latitude": 37.3349,
            "longitude": -122.0090,
            "horizontalAccuracy": -4,
            "networkName": "Office Wi-Fi",
            "networkInterface": " WiFi "
        ])

        let location = try JSONDecoder().decode(SampleLocation.self, from: data)

        XCTAssertNil(location.horizontalAccuracy)
        XCTAssertEqual(location.networkInterface, "wifi")
    }

    func testPingResultDecodesLegacyJSONWithoutLocation() throws {
        let original = PingResult.success(hostID: UUID(), latency: .milliseconds(12))
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(original)) as? [String: Any])
        object.removeValue(forKey: "location")

        let decoded = try JSONDecoder().decode(PingResult.self, from: JSONSerialization.data(withJSONObject: object))

        XCTAssertNil(decoded.location)
    }

    func testPingResultDecodingMapsUnknownEnumStringsToSafeFallbacks() throws {
        let original = PingResult.success(hostID: UUID(), latency: .milliseconds(12))
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(original)) as? [String: Any])
        object["method"] = "quic"
        object["failureReason"] = "exploded"

        let decoded = try JSONDecoder().decode(
            PingResult.self,
            from: JSONSerialization.data(withJSONObject: object)
        )

        XCTAssertEqual(decoded.method, .tcp)
        XCTAssertEqual(decoded.failureReason, .unknown)
        XCTAssertFalse(decoded.isSuccess)

        object["failureReason"] = 42
        XCTAssertThrowsError(
            try JSONDecoder().decode(PingResult.self, from: JSONSerialization.data(withJSONObject: object)),
            "a malformed non-string enum value is corrupt data and must still throw"
        )
    }

    func testNewFailureReasonsRoundTripThroughCodableWithConcreteCase() throws {
        let sample = PingResult.failure(
            hostID: UUID(),
            reason: .httpError,
            metadata: ProbeMetadata(note: "HTTP 500 response")
        )
        let encoded = try JSONEncoder().encode(sample)
        let json = try XCTUnwrap(String(data: encoded, encoding: .utf8))
        XCTAssertTrue(json.contains("\"failureReason\":\"httpError\""))

        let decoded = try JSONDecoder().decode(PingResult.self, from: encoded)
        XCTAssertEqual(decoded.failureReason, .httpError)
        XCTAssertEqual(decoded.metadata.note, "HTTP 500 response")
    }

    func testPingResultRejectsMissingMethodInsteadOfCoercingToTCP() throws {
        let sample = PingResult.success(hostID: UUID(), latency: .milliseconds(12))
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(sample)) as? [String: Any])
        object.removeValue(forKey: "method")

        XCTAssertThrowsError(
            try JSONDecoder().decode(PingResult.self, from: JSONSerialization.data(withJSONObject: object)),
            "a truncated sample without method must be rejected like a corrupt host blob"
        )
    }

    func testPingResultDecodesInvalidNestedLocationAsNil() throws {
        let original = PingResult.success(hostID: UUID(), latency: .milliseconds(12))
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(original)) as? [String: Any])
        object["location"] = [
            "latitude": 91,
            "longitude": -122.0090,
            "horizontalAccuracy": 5,
            "networkInterface": "wifi"
        ]

        let decoded = try JSONDecoder().decode(PingResult.self, from: JSONSerialization.data(withJSONObject: object))

        XCTAssertEqual(decoded.id, original.id)
        XCTAssertEqual(decoded.hostID, original.hostID)
        XCTAssertEqual(decoded.latency, original.latency)
        XCTAssertNil(decoded.location)
    }

    func testPingResultFactoriesAndMetadataCopyPreserveLocationCompatibility() throws {
        let location = try XCTUnwrap(SampleLocation(
            latitude: 37.3349,
            longitude: -122.0090,
            networkInterface: "cellular"
        ))
        let host = HostConfig(displayName: "Example", address: "example.com", method: .https)
        let direct = PingResult(
            hostID: UUID(),
            latency: .milliseconds(8),
            failureReason: nil,
            location: location
        )
        let success = PingResult.success(hostID: host.id, latency: .milliseconds(9), location: location)
        let failure = PingResult.failure(hostID: host.id, reason: .timeout, location: location)

        XCTAssertEqual(direct.location, location)
        XCTAssertEqual(success.location, location)
        XCTAssertEqual(failure.location, location)
        XCTAssertEqual(direct.withHostMetadata(from: host).location, location)
        XCTAssertNil(PingResult.success(hostID: host.id, latency: .milliseconds(10)).location)
    }

    func testHistoryExportRangePresetsIncludeMaxAndDefaultToOneHour() {
        XCTAssertEqual(HistoryExportRangePreset.default, .oneHour)
        XCTAssertEqual(HistoryExportRangePreset.allCases.map(\.rawValue), ["1m", "5m", "10m", "1h", "Max", "Custom"])
        XCTAssertEqual(PingHistoryRetention.maximumDays, 30)
        XCTAssertEqual(PingHistoryRetention.maximumDuration, .days(30))
        XCTAssertEqual(HistoryExportRangePreset.maximumDuration, 2_592_000)
        XCTAssertEqual(HistoryExportRangePreset.max.resolvedDuration(customValue: "99", customUnit: .days), 2_592_000)
        XCTAssertNil(HistoryExportRangePreset.custom.resolvedDuration(customValue: "abc", customUnit: .hours))
        XCTAssertEqual(HistoryExportRangePreset.custom.resolvedDuration(customValue: "2", customUnit: .hours), 7_200)
        XCTAssertEqual(HistoryExportRangePreset.custom.resolvedDuration(customValue: "1.5", customUnit: .days), 129_600)
        XCTAssertEqual(HistoryExportRangePreset.custom.resolvedDuration(customValue: "99", customUnit: .days), 2_592_000)
        XCTAssertEqual(HistoryExportRangePreset.custom.filenameComponent(customValue: "2", customUnit: .hours), "2h")
        XCTAssertEqual(HistoryExportRangePreset.max.filenameComponent(customValue: "2", customUnit: .hours), "max")
    }

    func testHostConfigValidationRequiresUsableNameAndAddress() {
        let invalid = HostConfig(displayName: "  ", address: "\n")
        let expectedErrors: [HostValidationError] = [.missingDisplayName, .missingAddress]
        XCTAssertEqual(invalid.validationErrors, expectedErrors)

        let valid = HostConfig(displayName: "Cloudflare", address: "1.1.1.1")
        XCTAssertTrue(valid.validationErrors.isEmpty)
    }

    func testHostConfigValidationRejectsAddressesThatLookLikeProcessOptions() {
        let invalid = HostConfig(displayName: "Injected", address: "-c 99", method: .icmp, port: nil)

        XCTAssertEqual(invalid.validationErrors, [.invalidAddress])
    }

    func testHostConfigValidationRejectsInvalidTimingAndThresholds() {
        let invalid = HostConfig(
            displayName: "Example",
            address: "example.com",
            port: 0,
            interval: .milliseconds(100),
            timeout: .milliseconds(50),
            thresholds: LatencyThresholds(degradedMilliseconds: 0, downAfterFailures: 0)
        )

        XCTAssertEqual(invalid.validationErrors, [
            .invalidPort,
            .intervalTooShort,
            .timeoutTooShort,
            .degradedThresholdTooLow
        ])
    }

    func testHostConfigValidationRequiresPortsForConnectionBasedMethods() {
        let tcp = HostConfig(displayName: "Example", address: "example.com", method: .tcp, port: nil)
        let udp = HostConfig(displayName: "Example", address: "example.com", method: .udp, port: nil)
        let icmp = HostConfig(displayName: "Example", address: "example.com", method: .icmp, port: nil)

        XCTAssertEqual(tcp.validationErrors, [.invalidPort])
        XCTAssertEqual(udp.validationErrors, [.invalidPort])
        XCTAssertTrue(icmp.validationErrors.isEmpty)
    }

    func testHostConfigApplyingMethodSetsMethodAwarePort() {
        var host = HostConfig(displayName: "Example", address: "example.com", method: .tcp, port: 443)

        host.apply(method: .https)
        XCTAssertEqual(host.method, .https)
        XCTAssertEqual(host.port, 443)

        host.apply(method: .udp)
        XCTAssertEqual(host.method, .udp)
        XCTAssertEqual(host.port, 53)

        host.apply(method: .icmp)
        XCTAssertEqual(host.method, .icmp)
        XCTAssertNil(host.port)

        host.apply(method: .starlink)
        XCTAssertEqual(host.method, .starlink)
        XCTAssertEqual(host.port, 9200)
    }

    func testDefaultHostsUseICMPAndExpectedNetworkTiers() {
        let hosts = HostConfig.defaultHosts(gatewayAddress: "192.168.42.1")

        XCTAssertEqual(hosts.map(\.displayName), ["Cloudflare DNS", "Google DNS", "Default Gateway"])
        XCTAssertEqual(hosts.map(\.address), ["1.1.1.1", "8.8.8.8", "192.168.42.1"])
        XCTAssertEqual(hosts.map(\.method), [.icmp, .icmp, .icmp])
        XCTAssertEqual(hosts.map(\.port), [nil, nil, nil])
        XCTAssertEqual(hosts.map(\.effectiveNetworkTier), [.upstream, .upstream, .localGateway])
    }

    func testHostConfigMigratorMigratesStockCloudflareTCPHostToHTTPS() {
        let legacy = HostConfig(
            id: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!,
            displayName: "Cloudflare DNS",
            address: "1.1.1.1",
            method: .tcp,
            port: 443
        )
        let customTCP = HostConfig(
            id: UUID(uuidString: "00000000-0000-0000-0000-000000000002")!,
            displayName: "My API",
            address: "1.1.1.1",
            method: .tcp,
            port: 443
        )
        let migrator = HostConfigMigrator()

        XCTAssertEqual(migrator.migrate(legacy).method, .https)
        XCTAssertEqual(migrator.migrate(customTCP).method, .tcp)
    }

    func testHostConfigMigratorLeavesForeignMethodHostsUntouched() throws {
        let host = HostConfig(
            id: UUID(uuidString: "00000000-0000-0000-0000-000000000003")!,
            displayName: "Cloudflare DNS",
            address: "1.1.1.1",
            method: .tcp,
            port: 443
        )
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(host)) as? [String: Any])
        object["method"] = "quic"
        let foreign = try JSONDecoder().decode(
            HostConfig.self,
            from: JSONSerialization.data(withJSONObject: object)
        )
        let migrator = HostConfigMigrator()

        XCTAssertFalse(migrator.requiresMigration([foreign]))
        let migrated = migrator.migrate(foreign)
        let reencoded = try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(migrated)) as? [String: Any]
        )
        XCTAssertEqual(reencoded["method"] as? String, "quic")
    }

    func testHealthRequiresConsecutiveFailuresBeforeDown() {
        let hostID = UUID()
        let thresholds = LatencyThresholds(degradedMilliseconds: 80, downAfterFailures: 3)
        var health = HostHealth(hostID: hostID, thresholds: thresholds)

        health.ingest(.success(hostID: hostID, latency: .milliseconds(21)))
        XCTAssertEqual(health.status, .healthy)
        XCTAssertEqual(health.consecutiveFailureCount, 0)

        health.ingest(.failure(hostID: hostID, reason: .timeout))
        XCTAssertEqual(health.status, .degraded)
        XCTAssertEqual(health.consecutiveFailureCount, 1)

        health.ingest(.failure(hostID: hostID, reason: .dnsFailure))
        XCTAssertEqual(health.status, .degraded)
        XCTAssertEqual(health.consecutiveFailureCount, 2)

        health.ingest(.failure(hostID: hostID, reason: .connectionRefused))
        XCTAssertEqual(health.status, .down)
        XCTAssertEqual(health.consecutiveFailureCount, 3)
    }

    func testDefaultThresholdMarks107MillisecondsDegraded() {
        let hostID = UUID()
        var health = HostHealth(hostID: hostID, thresholds: .defaults)

        health.ingest(.success(hostID: hostID, latency: .milliseconds(107)))

        XCTAssertEqual(health.status, .degraded)
    }

    func testSampleSeriesBoundsSamplesAndComputesStats() {
        let hostID = UUID()
        var series = SampleSeries(hostID: hostID, capacity: 4)

        series.append(.success(hostID: hostID, latency: .milliseconds(10)))
        series.append(.success(hostID: hostID, latency: .milliseconds(20)))
        series.append(.failure(hostID: hostID, reason: .timeout))
        series.append(.success(hostID: hostID, latency: .milliseconds(40)))
        series.append(.success(hostID: hostID, latency: .milliseconds(50)))

        XCTAssertEqual(series.samples.count, 4)
        XCTAssertEqual(series.stats.transmitted, 4)
        XCTAssertEqual(series.stats.received, 3)
        XCTAssertEqual(series.stats.lossPercent, 25, accuracy: 0.01)
        XCTAssertEqual(try XCTUnwrap(series.stats.minimumMilliseconds), 20, accuracy: 0.01)
        XCTAssertEqual(try XCTUnwrap(series.stats.averageMilliseconds), 110.0 / 3.0, accuracy: 0.01)
        XCTAssertEqual(try XCTUnwrap(series.stats.maximumMilliseconds), 50, accuracy: 0.01)
    }

    func testSampleSeriesPreservesOrderAfterCapacityGrowsOnWrappedBuffer() {
        let hostID = UUID()
        var series = SampleSeries(hostID: hostID, capacity: 3)

        // Fill the ring buffer past capacity so it wraps (drops the 10ms sample).
        series.append(.success(hostID: hostID, latency: .milliseconds(10)))
        series.append(.success(hostID: hostID, latency: .milliseconds(20)))
        series.append(.success(hostID: hostID, latency: .milliseconds(30)))
        series.append(.success(hostID: hostID, latency: .milliseconds(40)))

        // Grow capacity while wrapped, then keep appending.
        series.capacity = 5
        series.append(.success(hostID: hostID, latency: .milliseconds(50)))
        series.append(.success(hostID: hostID, latency: .milliseconds(60)))

        let latencies = series.samples.map { $0.latency?.milliseconds }
        XCTAssertEqual(latencies, [20, 30, 40, 50, 60])
    }

    func testSampleSeriesSamplesSinceKeepsOutOfOrderRecentSamples() {
        let hostID = UUID()
        let base = Date(timeIntervalSince1970: 10_000)
        var series = SampleSeries(hostID: hostID, capacity: 5)

        series.append(.success(hostID: hostID, latency: .milliseconds(10), timestamp: base.addingTimeInterval(10)))
        series.append(.success(hostID: hostID, latency: .milliseconds(20), timestamp: base.addingTimeInterval(-30)))
        series.append(.success(hostID: hostID, latency: .milliseconds(30), timestamp: base.addingTimeInterval(20)))

        let latencies = series.samples(since: base).map { $0.latency?.milliseconds }
        XCTAssertEqual(latencies, [10, 30])
    }

    func testStarlinkDropRateContributesToSampleLoss() {
        let hostID = UUID()
        let samples = [
            PingResult.success(
                hostID: hostID,
                latency: .milliseconds(40),
                metadata: ProbeMetadata(starlink: StarlinkTelemetry(popPingDropRate: 0.25))
            ),
            PingResult.success(
                hostID: hostID,
                latency: .milliseconds(45),
                metadata: ProbeMetadata(starlink: StarlinkTelemetry(popPingDropRate: 0.50))
            )
        ]

        let stats = SampleStats(samples: samples)

        XCTAssertEqual(stats.transmitted, 2)
        XCTAssertEqual(stats.received, 2)
        XCTAssertEqual(stats.lossPercent, 37.5, accuracy: 0.01)
    }

    func testMonitorSessionDurationValuesAreLimitedForIOSLiveActivity() {
        XCTAssertNil(MonitorSessionDuration.continuous.duration)
        XCTAssertEqual(MonitorSessionDuration.thirtySeconds.duration, .seconds(30))
        XCTAssertEqual(MonitorSessionDuration.oneMinute.duration, .seconds(60))
        XCTAssertEqual(MonitorSessionDuration.allCases, [.continuous, .thirtySeconds, .oneMinute])
        XCTAssertEqual(MonitorSessionDuration.continuous.displayName, "Live")
        XCTAssertEqual(MonitorSessionDuration.thirtySeconds.displayName, "30s")
        XCTAssertEqual(MonitorSessionDuration.oneMinute.displayName, "1m")
    }

    func testMonitorSessionStartsLiveAndComputesRemainingTime() {
        let hostID = UUID()
        let startedAt = Date(timeIntervalSince1970: 2_000)
        let policy = MonitorSessionPolicy()

        let session = MonitorSessionState(
            hostID: hostID,
            duration: .thirtySeconds,
            startedAt: startedAt,
            policy: policy
        )

        XCTAssertEqual(session.phase(at: startedAt.addingTimeInterval(1)), .live)
        XCTAssertEqual(session.remainingDuration(at: startedAt.addingTimeInterval(12)), .seconds(18))
        XCTAssertFalse(session.isExpired(at: startedAt.addingTimeInterval(29.9)))
    }

    func testMonitorSessionMarksStaleWhenLatestSampleAgesOut() {
        let hostID = UUID()
        let startedAt = Date(timeIntervalSince1970: 2_000)
        let policy = MonitorSessionPolicy(liveFreshness: .seconds(10), staleAfter: .seconds(15), probeInterval: .seconds(2))
        let result = PingResult.success(
            hostID: hostID,
            latency: .milliseconds(12),
            timestamp: startedAt.addingTimeInterval(4)
        )

        let session = MonitorSessionState(
            hostID: hostID,
            duration: .oneMinute,
            startedAt: startedAt,
            latestResult: result,
            policy: policy
        )

        XCTAssertEqual(session.phase(at: startedAt.addingTimeInterval(13)), .live)
        XCTAssertEqual(session.phase(at: startedAt.addingTimeInterval(20)), .stale)
    }

    func testMonitorSessionUpdateTakesNewestArrivalEvenWhenClockStepsBack() {
        let hostID = UUID()
        let startedAt = Date(timeIntervalSince1970: 2_000)
        let policy = MonitorSessionPolicy()
        let first = PingResult.success(
            hostID: hostID,
            latency: .milliseconds(12),
            timestamp: startedAt.addingTimeInterval(4)
        )
        let session = MonitorSessionState(
            hostID: hostID,
            duration: .oneMinute,
            startedAt: startedAt,
            latestResult: first,
            policy: policy
        )

        // The probe loop is sequential: a completion stamped slightly
        // earlier (wall clock stepped back) is still the newest sample and
        // must not be rejected until the clock catches up.
        let steppedBack = PingResult.success(
            hostID: hostID,
            latency: .milliseconds(15),
            timestamp: startedAt.addingTimeInterval(2)
        )
        XCTAssertEqual(session.updating(with: steppedBack).latestResult?.id, steppedBack.id)

        // A result for another host never enters this session.
        let foreign = PingResult.success(
            hostID: UUID(),
            latency: .milliseconds(9),
            timestamp: startedAt.addingTimeInterval(9)
        )
        XCTAssertEqual(session.updating(with: foreign).latestResult?.id, first.id)
    }

    func testMonitorSessionEndsAtSelectedDuration() {
        let hostID = UUID()
        let startedAt = Date(timeIntervalSince1970: 2_000)
        let session = MonitorSessionState(
            hostID: hostID,
            duration: .thirtySeconds,
            startedAt: startedAt,
            policy: MonitorSessionPolicy()
        )

        XCTAssertEqual(session.phase(at: startedAt.addingTimeInterval(30)), .ended)
        XCTAssertTrue(session.isExpired(at: startedAt.addingTimeInterval(30)))
        XCTAssertEqual(session.remainingDuration(at: startedAt.addingTimeInterval(31)), .zero)
    }

    func testMonitorSessionContinuousDurationDoesNotExpireByTime() {
        let hostID = UUID()
        let startedAt = Date(timeIntervalSince1970: 2_000)
        let session = MonitorSessionState(
            hostID: hostID,
            duration: .continuous,
            startedAt: startedAt,
            policy: MonitorSessionPolicy(staleAfter: .seconds(120))
        )

        XCTAssertNil(session.scheduledEndAt)
        XCTAssertEqual(session.phase(at: startedAt.addingTimeInterval(60)), .live)
        XCTAssertFalse(session.isExpired(at: startedAt.addingTimeInterval(60 * 60)))
        XCTAssertEqual(session.remainingDuration(at: startedAt.addingTimeInterval(60)), .zero)
    }

    func testMonitorSessionCanEndEarlyOnIOSExpiration() {
        let hostID = UUID()
        let startedAt = Date(timeIntervalSince1970: 2_000)
        let expiredAt = startedAt.addingTimeInterval(8)
        let session = MonitorSessionState(
            hostID: hostID,
            duration: .oneMinute,
            startedAt: startedAt,
            endedAt: expiredAt,
            endReason: .backgroundRuntimeExpired,
            policy: MonitorSessionPolicy()
        )

        XCTAssertEqual(session.phase(at: startedAt.addingTimeInterval(9)), .ended)
        XCTAssertEqual(session.endReason, .backgroundRuntimeExpired)
        XCTAssertEqual(session.remainingDuration(at: startedAt.addingTimeInterval(9)), .zero)
    }

    func testNotificationRulesCooldownAndRecovery() {
        let hostID = UUID()
        let rules = NotificationRuleSet(
            isEnabled: true,
            cooldown: .seconds(60),
            alertTypes: [.hostDown, .recovered, .highLatency],
            latencyThreshold: .milliseconds(100),
            highLatencyConsecutiveSamples: 1,
            notifyOnRecovery: true
        )
        var engine = AlertDecisionEngine(rules: rules)
        let base = Date(timeIntervalSince1970: 1_000)

        let highLatency = PingResult.success(hostID: hostID, latency: .milliseconds(125), timestamp: base)
        XCTAssertEqual(engine.evaluate(result: highLatency, previousStatus: .healthy, currentStatus: .degraded), .highLatency(hostID: hostID))

        let cooledDown = PingResult.success(hostID: hostID, latency: .milliseconds(180), timestamp: base.addingTimeInterval(30))
        XCTAssertNil(engine.evaluate(result: cooledDown, previousStatus: .degraded, currentStatus: .degraded))

        let down = PingResult.failure(hostID: hostID, reason: .timeout, timestamp: base.addingTimeInterval(90))
        XCTAssertEqual(engine.evaluate(result: down, previousStatus: .degraded, currentStatus: .down), .hostDown(hostID: hostID))

        let recovered = PingResult.success(hostID: hostID, latency: .milliseconds(20), timestamp: base.addingTimeInterval(170))
        XCTAssertEqual(engine.evaluate(result: recovered, previousStatus: .down, currentStatus: .healthy), .recovered(hostID: hostID))
    }

    func testHighLatencyAlertRequiresSustainedConsecutiveSamplesAndResetsOnRecovery() {
        let hostID = UUID()
        let rules = NotificationRuleSet(
            isEnabled: true,
            cooldown: .seconds(60),
            alertTypes: [.highLatency],
            latencyThreshold: .milliseconds(100),
            highLatencyConsecutiveSamples: 5,
            notifyOnRecovery: true
        )
        var engine = AlertDecisionEngine(rules: rules)
        let base = Date(timeIntervalSince1970: 2_000)

        for index in 0..<4 {
            let result = PingResult.success(
                hostID: hostID,
                latency: .milliseconds(150),
                timestamp: base.addingTimeInterval(Double(index))
            )
            XCTAssertNil(engine.evaluate(result: result, previousStatus: .degraded, currentStatus: .degraded))
        }

        let recovered = PingResult.success(hostID: hostID, latency: .milliseconds(20), timestamp: base.addingTimeInterval(4))
        XCTAssertNil(engine.evaluate(result: recovered, previousStatus: .degraded, currentStatus: .healthy))

        for index in 5..<9 {
            let result = PingResult.success(
                hostID: hostID,
                latency: .milliseconds(150),
                timestamp: base.addingTimeInterval(Double(index))
            )
            XCTAssertNil(engine.evaluate(result: result, previousStatus: .degraded, currentStatus: .degraded))
        }

        let sustained = PingResult.success(hostID: hostID, latency: .milliseconds(150), timestamp: base.addingTimeInterval(9))
        XCTAssertEqual(engine.evaluate(result: sustained, previousStatus: .degraded, currentStatus: .degraded), .highLatency(hostID: hostID))
    }

    func testBackwardClockStepUsesMonotonicCooldownForNewHostDownAlert() {
        let hostID = UUID()
        let rules = NotificationRuleSet(
            isEnabled: true,
            cooldown: .seconds(300),
            alertTypes: [.hostDown, .recovered],
            notifyOnRecovery: true
        )
        let clock = TestMonotonicClock()
        var engine = AlertDecisionEngine(rules: rules, monotonicNow: { clock.now })

        XCTAssertEqual(
            engine.evaluate(
                result: .failure(hostID: hostID, reason: .timeout, timestamp: Date(timeIntervalSince1970: 1_000)),
                previousStatus: .healthy,
                currentStatus: .down
            ),
            .hostDown(hostID: hostID)
        )
        XCTAssertEqual(
            engine.evaluate(
                result: .success(hostID: hostID, latency: .milliseconds(5), timestamp: Date(timeIntervalSince1970: 1_400)),
                previousStatus: .down,
                currentStatus: .healthy
            ),
            .recovered(hostID: hostID)
        )
        // Wall clock stepped backward to 500; 10 real seconds after the first
        // alert (less than the 300s cooldown) must still be suppressed.
        clock.advance(by: .seconds(10))
        XCTAssertNil(
            engine.evaluate(
                result: .failure(hostID: hostID, reason: .timeout, timestamp: Date(timeIntervalSince1970: 502)),
                previousStatus: .healthy,
                currentStatus: .down
            ),
            "backward wall-clock step must not bypass the cooldown before monotonic time elapses"
        )
        // Once 300 real seconds have elapsed, the new outage alerts even
        // though wall-clock timestamps remain behind the prior alert.
        clock.advance(by: .seconds(291))
        XCTAssertEqual(
            engine.evaluate(
                result: .failure(hostID: hostID, reason: .timeout, timestamp: Date(timeIntervalSince1970: 502)),
                previousStatus: .healthy,
                currentStatus: .down
            ),
            .hostDown(hostID: hostID)
        )
    }

    func testCooldownUsesMonotonicTimeAcrossBackwardThenForwardWallSteps() {
        let clock = TestMonotonicClock()
        var engine = AlertDecisionEngine(
            rules: NotificationRuleSet(
                isEnabled: true,
                cooldown: .seconds(300),
                alertTypes: [.networkChange]
            ),
            monotonicNow: { clock.now }
        )
        XCTAssertNotNil(
            engine.evaluateNetworkChange(
                previousGateway: "a",
                currentGateway: "b",
                at: Date(timeIntervalSince1970: 1_000)
            )
        )
        clock.advance(by: .seconds(300))
        XCTAssertNotNil(
            engine.evaluateNetworkChange(
                previousGateway: "b",
                currentGateway: "a",
                at: Date(timeIntervalSince1970: 400)
            ),
            "five real minutes elapsed after a backward wall-clock step"
        )
        // Clock corrected forward by ~13 minutes one second after the second
        // alert: monotonic cooldown must still suppress the third.
        clock.advance(by: .seconds(1))
        XCTAssertNil(
            engine.evaluateNetworkChange(
                previousGateway: "a",
                currentGateway: "c",
                at: Date(timeIntervalSince1970: 1_200)
            ),
            "forward wall-clock correction must not bypass the remaining monotonic cooldown"
        )
    }

    func testDiagnosisIgnoresHTTP5xxForConnectivityTierStatus() {
        let gateway = HostConfig(displayName: "Gateway", address: "192.168.1.1", tier: .localGateway, method: .tcp, port: 80)
        let healthyWeb = HostConfig(displayName: "Web A", address: "a.example", tier: .remoteService, method: .https, port: 443)
        let failingWeb = HostConfig(
            displayName: "Web B",
            address: "b.example",
            tier: .remoteService,
            method: .https,
            port: 443,
            thresholds: LatencyThresholds(degradedMilliseconds: 100, downAfterFailures: 1)
        )
        let date = Date(timeIntervalSince1970: 5_100)
        let healthyGateway = PingResult.success(hostID: gateway.id, latency: .milliseconds(5), timestamp: date)
            .withHostMetadata(from: gateway)
        let healthyA = PingResult.success(hostID: healthyWeb.id, latency: .milliseconds(20), timestamp: date)
            .withHostMetadata(from: healthyWeb)
        let httpB = PingResult.failure(hostID: failingWeb.id, reason: .httpError, timestamp: date)
            .withHostMetadata(from: failingWeb)

        func health(for host: HostConfig, result: PingResult) -> HostHealth {
            var health = HostHealth(hostID: host.id, thresholds: host.thresholds)
            health.ingest(result)
            return health
        }
        let rules = NotificationRuleSet(isEnabled: true, cooldown: .zero, alertTypes: [.internetLoss])
        let diagnoser = NetworkPerspectiveDiagnoser()

        let httpHealth: [UUID: HostHealth] = [
            gateway.id: health(for: gateway, result: healthyGateway),
            healthyWeb.id: health(for: healthyWeb, result: healthyA),
            failingWeb.id: health(for: failingWeb, result: httpB),
        ]
        let httpDiagnosis = diagnoser.diagnose(hosts: [gateway, healthyWeb, failingWeb], healthByHost: httpHealth)
        XCTAssertEqual(httpDiagnosis.scope, .allReachable)
        XCTAssertEqual(httpDiagnosis.evidenceNote, "3/3 monitored hosts healthy")
        XCTAssertTrue(httpDiagnosis.detail.contains("3 monitored hosts responding"), httpDiagnosis.detail)
        var engine = AlertDecisionEngine(rules: rules)
        XCTAssertNil(
            engine.diagnosisAlertCandidate(httpDiagnosis, at: date),
            "HTTP 5xx service failure must not produce an internet-loss diagnosis alert: \(httpDiagnosis)"
        )

        let degradedWeb = HostConfig(
            displayName: "Web C",
            address: "c.example",
            tier: .remoteService,
            method: .https,
            port: 443,
            thresholds: LatencyThresholds(degradedMilliseconds: 100, downAfterFailures: 5)
        )
        let httpC = PingResult.failure(hostID: degradedWeb.id, reason: .httpError, timestamp: date)
            .withHostMetadata(from: degradedWeb)
        var degradedHealth = HostHealth(hostID: degradedWeb.id, thresholds: degradedWeb.thresholds)
        degradedHealth.ingest(httpC)
        XCTAssertEqual(degradedHealth.status, .degraded)
        let degradedDiagnosis = diagnoser.diagnose(
            hosts: [degradedWeb],
            healthByHost: [degradedWeb.id: degradedHealth]
        )
        XCTAssertEqual(
            degradedDiagnosis.scope,
            .allReachable,
            "an HTTP 5xx before the down threshold must not trigger path-degradation diagnosis: \(degradedDiagnosis)"
        )
        XCTAssertEqual(degradedDiagnosis.evidenceNote, "1/1 monitored hosts healthy")
        XCTAssertTrue(degradedDiagnosis.detail.contains("1 monitored host responding"), degradedDiagnosis.detail)

        let connB = PingResult.failure(hostID: failingWeb.id, reason: .networkUnavailable, timestamp: date)
            .withHostMetadata(from: failingWeb)
        let connHealth = httpHealth.merging([failingWeb.id: health(for: failingWeb, result: connB)]) { _, new in new }
        let connDiagnosis = diagnoser.diagnose(hosts: [gateway, healthyWeb, failingWeb], healthByHost: connHealth)
        var positiveEngine = AlertDecisionEngine(rules: rules)
        XCTAssertEqual(
            positiveEngine.diagnosisAlertCandidate(connDiagnosis, at: date)?.decision,
            .internetLoss
        )
    }

    func testHTTP5xxResponsesDoNotCountAsInternetLossConnectivityFailures() {
        let hostA = HostConfig(displayName: "HTTPS A", address: "a.example", method: .https, port: 443)
        let hostB = HostConfig(displayName: "HTTPS B", address: "b.example", method: .https, port: 443)
        let date = Date(timeIntervalSince1970: 5_000)
        let rules = NotificationRuleSet(isEnabled: true, cooldown: .zero, alertTypes: [.internetLoss])
        let httpA = PingResult.failure(hostID: hostA.id, reason: .httpError, timestamp: date)
            .withHostMetadata(from: hostA)
        let httpB = PingResult.failure(hostID: hostB.id, reason: .httpError, timestamp: date)
            .withHostMetadata(from: hostB)

        func health(for host: HostConfig, result: PingResult) -> HostHealth {
            var health = HostHealth(hostID: host.id, thresholds: host.thresholds)
            health.ingest(result)
            return health
        }
        var coordinator = BroadOutageAlertCoordinator()
        XCTAssertNil(
            coordinator.aggregateCandidate(
                hosts: [hostA, hostB],
                healthByHost: [
                    hostA.id: health(for: hostA, result: httpA),
                    hostB.id: health(for: hostB, result: httpB),
                ],
                rules: rules
            ),
            "HTTP 5xx responses prove connectivity and must not aggregate as internet loss"
        )
        var engine = AlertDecisionEngine(rules: rules)
        XCTAssertNil(engine.evaluateInternetLoss(results: [httpA, httpB], at: date))

        let connA = PingResult.failure(hostID: hostA.id, reason: .networkUnavailable, timestamp: date)
            .withHostMetadata(from: hostA)
        let connB = PingResult.failure(hostID: hostB.id, reason: .networkUnavailable, timestamp: date)
            .withHostMetadata(from: hostB)
        var connectionCoordinator = BroadOutageAlertCoordinator()
        guard case let .internetLoss(connectionResults) = connectionCoordinator.aggregateCandidate(
            hosts: [hostA, hostB],
            healthByHost: [
                hostA.id: health(for: hostA, result: connA),
                hostB.id: health(for: hostB, result: connB),
            ],
            rules: rules
        ) else {
            return XCTFail("failed connections must aggregate as internet loss")
        }
        XCTAssertEqual(Set(connectionResults.map(\.hostID)), [hostA.id, hostB.id])
        XCTAssertEqual(engine.evaluateInternetLoss(results: [connA, connB], at: date), .internetLoss)
    }

    func testTransitionAlertCooldownIsScopedPerHost() {
        let hostA = UUID()
        let hostB = UUID()
        let rules = NotificationRuleSet(
            isEnabled: true,
            cooldown: .seconds(300),
            alertTypes: [.hostDown, .recovered],
            latencyThreshold: .milliseconds(250),
            notifyOnRecovery: true
        )
        var engine = AlertDecisionEngine(rules: rules)
        let base = Date(timeIntervalSince1970: 1_500)

        XCTAssertEqual(
            engine.evaluate(
                result: .failure(hostID: hostA, reason: .timeout, timestamp: base),
                previousStatus: .healthy,
                currentStatus: .down
            ),
            .hostDown(hostID: hostA)
        )
        // Host B's down transition happens exactly once, so if host A's alert had
        // consumed a shared cooldown, B's outage would be lost forever.
        XCTAssertEqual(
            engine.evaluate(
                result: .failure(hostID: hostB, reason: .timeout, timestamp: base.addingTimeInterval(60)),
                previousStatus: .healthy,
                currentStatus: .down
            ),
            .hostDown(hostID: hostB)
        )
        // Recovery is a separate alert type and is not gated by hostDown's cooldown.
        XCTAssertEqual(
            engine.evaluate(
                result: .success(hostID: hostA, latency: .milliseconds(5), timestamp: base.addingTimeInterval(90)),
                previousStatus: .down,
                currentStatus: .healthy
            ),
            .recovered(hostID: hostA)
        )
        // The same host flapping back down inside its own cooldown stays suppressed.
        XCTAssertNil(
            engine.evaluate(
                result: .failure(hostID: hostA, reason: .timeout, timestamp: base.addingTimeInterval(120)),
                previousStatus: .healthy,
                currentStatus: .down
            )
        )
    }

    func testDiagnosisAlertCandidateConsumesCooldownOnlyOnceCommitted() throws {
        var engine = AlertDecisionEngine(rules: NotificationRuleSet(
            isEnabled: true,
            cooldown: .seconds(300),
            alertTypes: [.upstreamDown],
            latencyThreshold: .milliseconds(250),
            notifyOnRecovery: true
        ))
        let base = Date(timeIntervalSince1970: 6_000)
        let diagnosis = NetworkPerspectiveDiagnosis(
            scope: .upstream,
            title: "Upstream path down",
            detail: "test",
            affectedHostIDs: [UUID()],
            verdict: .upstreamDown,
            confidence: .high,
            faultTier: .upstream
        )

        // An uncommitted (i.e. suppressed) candidate must not consume the
        // cooldown or the signature dedupe of a later, actually-delivered alert.
        XCTAssertEqual(engine.diagnosisAlertCandidate(diagnosis, at: base)?.decision, .upstreamDown)
        let delivered = try XCTUnwrap(engine.diagnosisAlertCandidate(diagnosis, at: base.addingTimeInterval(5)))
        XCTAssertEqual(delivered.decision, .upstreamDown)

        engine.commit(delivered)
        XCTAssertNil(engine.diagnosisAlertCandidate(diagnosis, at: base.addingTimeInterval(10)))
    }

    func testTransitionAlertCandidateConsumesCooldownOnlyOnceCommitted() throws {
        let hostID = UUID()
        var engine = AlertDecisionEngine(rules: NotificationRuleSet(
            isEnabled: true,
            cooldown: .seconds(300),
            alertTypes: [.hostDown],
            latencyThreshold: .milliseconds(250),
            notifyOnRecovery: true
        ))
        let base = Date(timeIntervalSince1970: 6_500)

        // An uncommitted (i.e. elided) candidate must not consume the per-host
        // cooldown of a later, actually-delivered alert.
        XCTAssertEqual(
            engine.transitionAlertCandidate(
                result: .failure(hostID: hostID, reason: .timeout, timestamp: base),
                previousStatus: .healthy,
                currentStatus: .down
            )?.decision,
            .hostDown(hostID: hostID)
        )
        let delivered = try XCTUnwrap(engine.transitionAlertCandidate(
            result: .failure(hostID: hostID, reason: .timeout, timestamp: base.addingTimeInterval(60)),
            previousStatus: .healthy,
            currentStatus: .down
        ))
        XCTAssertEqual(delivered.decision, .hostDown(hostID: hostID))

        engine.commit(delivered)
        XCTAssertNil(engine.transitionAlertCandidate(
            result: .failure(hostID: hostID, reason: .timeout, timestamp: base.addingTimeInterval(120)),
            previousStatus: .healthy,
            currentStatus: .down
        ))
    }

    func testNotificationRulesDetectNetworkChangeAndInternetLoss() {
        let hostID = UUID()
        let rules = NotificationRuleSet(
            isEnabled: true,
            cooldown: .seconds(60),
            alertTypes: [.networkChange, .internetLoss],
            latencyThreshold: .milliseconds(250),
            notifyOnRecovery: true
        )
        var engine = AlertDecisionEngine(rules: rules)
        let date = Date(timeIntervalSince1970: 2_000)

        XCTAssertEqual(
            engine.evaluateNetworkChange(previousGateway: "192.168.1.1", currentGateway: "192.168.4.1", at: date),
            .networkChange(previousGateway: "192.168.1.1", currentGateway: "192.168.4.1")
        )
        XCTAssertNil(engine.evaluateNetworkChange(previousGateway: "192.168.1.1", currentGateway: nil, at: date))

        let results = [PingResult.failure(hostID: hostID, reason: .timeout, timestamp: date.addingTimeInterval(90))]
        XCTAssertEqual(
            engine.evaluateInternetLoss(results: results, at: date.addingTimeInterval(90)),
            .internetLoss
        )
    }

    func testInternetLossSensitivityCanBeTuned() {
        let failedHostID = UUID()
        let healthyHostID = UUID()
        let date = Date(timeIntervalSince1970: 2_100)
        let results = [
            PingResult.failure(hostID: failedHostID, reason: .timeout, timestamp: date),
            PingResult.success(hostID: healthyHostID, latency: .milliseconds(20), timestamp: date)
        ]

        var defaultEngine = AlertDecisionEngine(rules: NotificationRuleSet(
            isEnabled: true,
            cooldown: .seconds(60),
            alertTypes: [.internetLoss],
            latencyThreshold: .milliseconds(250),
            notifyOnRecovery: true
        ))
        XCTAssertNil(defaultEngine.evaluateInternetLoss(results: results, at: date))

        var sensitiveEngine = AlertDecisionEngine(rules: NotificationRuleSet(
            isEnabled: true,
            cooldown: .seconds(60),
            alertTypes: [.internetLoss],
            latencyThreshold: .milliseconds(250),
            internetLossFailureRatio: 0.5,
            notifyOnRecovery: true
        ))
        XCTAssertEqual(sensitiveEngine.evaluateInternetLoss(results: results, at: date), .internetLoss)
    }

    func testNotificationRulesIncludeSpecificDiagnosisAlertsByDefault() {
        let rules = NotificationRuleSet()

        XCTAssertTrue(rules.alertTypes.contains(.localNetworkDown))
        XCTAssertTrue(rules.alertTypes.contains(.ispPathDown))
        XCTAssertTrue(rules.alertTypes.contains(.upstreamDown))
        XCTAssertTrue(rules.alertTypes.contains(.remoteServiceDown))
        XCTAssertFalse(rules.alertTypes.contains(.pathDegraded))
    }

    func testDiagnosisAlertsUseSpecificTypesWhenHighConfidence() {
        let hostID = UUID()
        var engine = AlertDecisionEngine(rules: NotificationRuleSet(
            isEnabled: true,
            cooldown: .seconds(60),
            alertTypes: [.upstreamDown, .internetLoss, .recovered],
            latencyThreshold: .milliseconds(250),
            notifyOnRecovery: true
        ))
        let base = Date(timeIntervalSince1970: 3_000)

        let diagnosis = NetworkPerspectiveDiagnosis(
            scope: .upstream,
            title: "Upstream path down",
            detail: "test",
            affectedHostIDs: [hostID],
            verdict: .upstreamDown,
            confidence: .high,
            faultTier: .upstream
        )

        XCTAssertEqual(engine.evaluateDiagnosis(diagnosis, at: base), .upstreamDown)
        XCTAssertNil(engine.evaluateDiagnosis(diagnosis, at: base.addingTimeInterval(5)))
        XCTAssertNil(
            engine.evaluateDiagnosis(
                NetworkPerspectiveDiagnosis(
                    scope: .allReachable,
                    title: "Everything reachable",
                    detail: "test",
                    verdict: .allReachable
                ),
                at: base.addingTimeInterval(90)
            )
        )
    }

    func testMultipleFailuresUsesRemoteServiceDownPreferenceAndDecision() {
        let hostIDs = [UUID(), UUID()]
        var engine = AlertDecisionEngine(rules: NotificationRuleSet(
            isEnabled: true,
            cooldown: .seconds(60),
            alertTypes: [.remoteServiceDown],
            latencyThreshold: .milliseconds(250),
            notifyOnRecovery: true
        ))
        let diagnosis = NetworkPerspectiveDiagnosis(
            scope: .remoteService,
            title: "Multiple failures",
            detail: "test",
            affectedHostIDs: hostIDs,
            verdict: .multipleFailures(hostIDs: hostIDs),
            confidence: .high,
            faultTier: .remoteService
        )

        XCTAssertEqual(
            engine.evaluateDiagnosis(diagnosis, at: Date(timeIntervalSince1970: 3_500)),
            .remoteServiceDown(hostIDs: hostIDs)
        )
    }

    func testTentativeDiagnosisAlertsFallBackToInternetLoss() {
        let hostID = UUID()
        var engine = AlertDecisionEngine(rules: NotificationRuleSet(
            isEnabled: true,
            cooldown: .seconds(60),
            alertTypes: [.upstreamDown, .internetLoss],
            latencyThreshold: .milliseconds(250),
            notifyOnRecovery: true
        ))

        let diagnosis = NetworkPerspectiveDiagnosis(
            scope: .upstream,
            title: "Upstream path down",
            detail: "test",
            affectedHostIDs: [hostID],
            verdict: .upstreamDown,
            confidence: .tentative,
            faultTier: .upstream
        )

        XCTAssertEqual(engine.evaluateDiagnosis(diagnosis, at: Date(timeIntervalSince1970: 4_000)), .internetLoss)
    }

    func testSensitiveDiagnosisAlertsUseSpecificTentativeFailures() {
        let hostID = UUID()
        var engine = AlertDecisionEngine(rules: NotificationRuleSet(
            isEnabled: true,
            cooldown: .seconds(60),
            alertTypes: [.upstreamDown, .internetLoss],
            latencyThreshold: .milliseconds(250),
            diagnosisSensitivity: .sensitive,
            notifyOnRecovery: true
        ))

        let diagnosis = NetworkPerspectiveDiagnosis(
            scope: .upstream,
            title: "Upstream path down",
            detail: "test",
            affectedHostIDs: [hostID],
            verdict: .upstreamDown,
            confidence: .tentative,
            faultTier: .upstream
        )

        XCTAssertEqual(engine.evaluateDiagnosis(diagnosis, at: Date(timeIntervalSince1970: 4_100)), .upstreamDown)
    }

    func testDegradedDiagnosisAlertIsOptIn() {
        var engine = AlertDecisionEngine(rules: NotificationRuleSet())
        let diagnosis = NetworkPerspectiveDiagnosis(
            scope: .partialDegradation,
            title: "Internet check degraded",
            detail: "test",
            verdict: .partialDegradation(tier: .upstream),
            confidence: .high,
            faultTier: .upstream
        )

        XCTAssertNil(engine.evaluateDiagnosis(diagnosis, at: Date(timeIntervalSince1970: 5_000)))

        var enabledEngine = AlertDecisionEngine(rules: NotificationRuleSet(
            alertTypes: [.pathDegraded],
            pathDegradedConsecutiveSamples: 1
        ))
        XCTAssertEqual(enabledEngine.evaluateDiagnosis(diagnosis, at: Date(timeIntervalSince1970: 5_100)), .pathDegraded(tier: .upstream))
    }

    func testPathDegradedAlertRequiresRepeatedDiagnoses() {
        var engine = AlertDecisionEngine(rules: NotificationRuleSet(
            isEnabled: true,
            cooldown: .seconds(60),
            alertTypes: [.pathDegraded],
            latencyThreshold: .milliseconds(250),
            pathDegradedConsecutiveSamples: 3,
            notifyOnRecovery: true
        ))
        let diagnosis = NetworkPerspectiveDiagnosis(
            scope: .partialDegradation,
            title: "Internet check degraded",
            detail: "test",
            verdict: .partialDegradation(tier: .upstream),
            confidence: .high,
            faultTier: .upstream
        )

        XCTAssertNil(engine.evaluateDiagnosis(diagnosis, at: Date(timeIntervalSince1970: 5_300)))
        XCTAssertNil(engine.evaluateDiagnosis(diagnosis, at: Date(timeIntervalSince1970: 5_301)))
        XCTAssertEqual(engine.evaluateDiagnosis(diagnosis, at: Date(timeIntervalSince1970: 5_302)), .pathDegraded(tier: .upstream))
        XCTAssertNil(engine.evaluateDiagnosis(diagnosis, at: Date(timeIntervalSince1970: 5_303)))
    }

    func testNotificationRulesRoundTripForSettingsPersistence() throws {
        let rules = NotificationRuleSet(
            isEnabled: true,
            cooldown: .seconds(120),
            alertTypes: [.hostDown, .recovered],
            latencyThreshold: .milliseconds(180),
            highLatencyConsecutiveSamples: 7,
            internetLossFailureRatio: 0.75,
            diagnosisSensitivity: .sensitive,
            pathDegradedConsecutiveSamples: 4,
            notifyOnRecovery: true
        )

        let data = try JSONEncoder().encode(rules)
        let decoded = try JSONDecoder().decode(NotificationRuleSet.self, from: data)

        XCTAssertEqual(decoded, rules)
        XCTAssertFalse(decoded.alertTypes.contains(.highLatency))
    }

    func testNotificationRulesDecodeMissingConsecutiveLatencySettingWithDefault() throws {
        let rules = NotificationRuleSet(
            isEnabled: true,
            cooldown: .seconds(120),
            alertTypes: [.highLatency],
            latencyThreshold: .milliseconds(300),
            highLatencyConsecutiveSamples: 8,
            internetLossFailureRatio: 0.5,
            diagnosisSensitivity: .sensitive,
            pathDegradedConsecutiveSamples: 6,
            notifyOnRecovery: false
        )
        var object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(rules)) as! [String: Any]
        object.removeValue(forKey: "highLatencyConsecutiveSamples")
        object.removeValue(forKey: "internetLossFailureRatio")
        object.removeValue(forKey: "diagnosisSensitivity")
        object.removeValue(forKey: "pathDegradedConsecutiveSamples")
        let data = try JSONSerialization.data(withJSONObject: object)

        let decoded = try JSONDecoder().decode(NotificationRuleSet.self, from: data)

        XCTAssertEqual(decoded.highLatencyConsecutiveSamples, 5)
        XCTAssertEqual(decoded.internetLossFailureRatio, 1.0)
        XCTAssertEqual(decoded.diagnosisSensitivity, .balanced)
        XCTAssertEqual(decoded.pathDegradedConsecutiveSamples, 3)
        XCTAssertEqual(decoded.latencyThreshold.milliseconds, 300)
        XCTAssertFalse(decoded.notifyOnRecovery)
    }

    func testNotificationAlertStylePresetsApplyExpectedRules() {
        let quiet = NotificationRuleSet(style: .quiet)
        XCTAssertEqual(quiet.alertStyle, .quiet)
        XCTAssertTrue(quiet.alertTypes.contains(.hostDown))
        XCTAssertTrue(quiet.alertTypes.contains(.recovered))
        XCTAssertTrue(quiet.alertTypes.contains(.internetLoss))
        XCTAssertTrue(quiet.alertTypes.contains(.localNetworkDown))
        XCTAssertTrue(quiet.alertTypes.contains(.ispPathDown))
        XCTAssertTrue(quiet.alertTypes.contains(.upstreamDown))
        XCTAssertTrue(quiet.alertTypes.contains(.remoteServiceDown))
        XCTAssertFalse(quiet.alertTypes.contains(.highLatency))
        XCTAssertFalse(quiet.alertTypes.contains(.networkChange))
        XCTAssertFalse(quiet.alertTypes.contains(.pathDegraded))
        XCTAssertEqual(quiet.highLatencyConsecutiveSamples, 10)
        XCTAssertEqual(quiet.pathDegradedConsecutiveSamples, 5)

        let balanced = NotificationRuleSet(style: .balanced)
        XCTAssertEqual(balanced.alertStyle, .balanced)
        XCTAssertTrue(balanced.alertTypes.contains(.highLatency))
        XCTAssertFalse(balanced.alertTypes.contains(.networkChange))
        XCTAssertFalse(balanced.alertTypes.contains(.pathDegraded))
        XCTAssertEqual(balanced.highLatencyConsecutiveSamples, 5)
        XCTAssertEqual(balanced.internetLossFailureRatio, 1.0)
        XCTAssertEqual(balanced.diagnosisSensitivity, .balanced)
        XCTAssertEqual(balanced.pathDegradedConsecutiveSamples, 3)

        let verbose = NotificationRuleSet(style: .verbose)
        XCTAssertEqual(verbose.alertStyle, .verbose)
        XCTAssertEqual(verbose.alertTypes, Set(AlertType.allCases))
        XCTAssertEqual(verbose.highLatencyConsecutiveSamples, 3)
        XCTAssertEqual(verbose.internetLossFailureRatio, 0.75)
        XCTAssertEqual(verbose.diagnosisSensitivity, .sensitive)
        XCTAssertEqual(verbose.pathDegradedConsecutiveSamples, 2)
    }

    func testNotificationAlertStyleDetectsCustomRules() {
        var rules = NotificationRuleSet(style: .balanced)
        rules.highLatencyConsecutiveSamples = 6

        XCTAssertEqual(rules.alertStyle, .custom)

        rules.apply(style: .quiet)
        XCTAssertEqual(rules.alertStyle, .quiet)
    }

    func testHostConfigIdentifiesLocalNetworkAddresses() {
        XCTAssertTrue(HostConfig(displayName: "Router", address: "192.168.1.1").requiresLocalNetworkPermission)
        XCTAssertTrue(HostConfig(displayName: "Link Local", address: "169.254.1.4").requiresLocalNetworkPermission)
        XCTAssertFalse(HostConfig(displayName: "Google", address: "8.8.8.8").requiresLocalNetworkPermission)
        XCTAssertFalse(HostConfig(displayName: "Domain", address: "example.com").requiresLocalNetworkPermission)
    }

    func testNetworkStatusPaletteIsSeparateFromPingHealth() {
        XCTAssertEqual(NetworkConnectivityStatus.connected.displayName, "Connected")
        XCTAssertEqual(NetworkConnectivityStatus.connected.defaultColorHex, "#7DC45B")
        XCTAssertEqual(NetworkConnectivityStatus.noInternet.defaultColorHex, "#F08A3C")
        XCTAssertEqual(NetworkConnectivityStatus.noIPAddress.defaultColorHex, "#FFD24A")
        XCTAssertEqual(NetworkConnectivityStatus.notConnected.defaultColorHex, "#F05B5F")
        XCTAssertEqual(NetworkConnectivityStatus.defaultAlertStatuses, [.noInternet])
    }

    func testHostNotificationPolicyHasUserFacingLabels() {
        XCTAssertEqual(HostNotificationPolicy.inherit.displayName, "Use Global Settings")
        XCTAssertEqual(HostNotificationPolicy.enabled.displayName, "Always Notify")
        XCTAssertEqual(HostNotificationPolicy.muted.displayName, "Muted")
    }

    func testNetworkPerspectiveDiagnosesEverythingReachable() {
        let host = HostConfig(id: UUID(), displayName: "Cloudflare", address: "1.1.1.1")
        let diagnosis = NetworkPerspectiveDiagnoser().diagnose(
            hosts: [host],
            healthByHost: [host.id: health(for: host, statusAfter: [.success(hostID: host.id, latency: .milliseconds(12))])]
        )

        XCTAssertEqual(diagnosis.scope, .allReachable)
        XCTAssertEqual(diagnosis.title, "Everything reachable")
        XCTAssertEqual(diagnosis.verdict, .allReachable)
        XCTAssertEqual(diagnosis.confidence, .high)
        XCTAssertNil(diagnosis.faultTier)
        XCTAssertEqual(diagnosis.evidenceNote, "1/1 monitored hosts healthy")
        assertEvidence(
            diagnosis.tierEvidence,
            equals: [
                (.upstream, total: 1, healthy: 1, degraded: 0, down: 0)
            ]
        )
    }

    func testNetworkTierClassifierInfersAndAllowsExplicitOverride() {
        let classifier = NetworkTierClassifier()

        XCTAssertEqual(classifier.tier(for: HostConfig(displayName: "Default Gateway", address: "203.0.113.1")), .localGateway)
        XCTAssertEqual(classifier.tier(for: HostConfig(displayName: "Router", address: "192.168.1.1")), .localGateway)
        XCTAssertEqual(classifier.tier(for: HostConfig(displayName: "Cloudflare", address: "1.1.1.1")), .upstream)
        XCTAssertEqual(classifier.tier(for: HostConfig(displayName: "Google", address: "8.8.8.8")), .upstream)
        XCTAssertEqual(classifier.tier(for: HostConfig(displayName: "Example", address: "example.com")), .remoteService)
        XCTAssertEqual(classifier.tier(for: HostConfig(displayName: "ISP Resolver", address: "1.1.1.1", tier: .ispEdge)), .ispEdge)
        XCTAssertEqual(classifier.tier(for: .defaultStarlinkDish), .localGateway)
    }

    func testNetworkPerspectivePrioritizesDefaultGatewayFailure() {
        let gateway = HostConfig(id: UUID(), displayName: "Default Gateway", address: "192.168.1.1", thresholds: LatencyThresholds(downAfterFailures: 1))
        let remote = HostConfig(id: UUID(), displayName: "Cloudflare", address: "1.1.1.1", thresholds: LatencyThresholds(downAfterFailures: 1))
        let diagnosis = NetworkPerspectiveDiagnoser().diagnose(
            hosts: [gateway, remote],
            healthByHost: [
                gateway.id: health(for: gateway, statusAfter: [.failure(hostID: gateway.id, reason: .timeout)]),
                remote.id: health(for: remote, statusAfter: [.failure(hostID: remote.id, reason: .timeout)])
            ]
        )

        XCTAssertEqual(diagnosis.scope, .localNetwork)
        XCTAssertEqual(diagnosis.title, "Default gateway down")
        XCTAssertEqual(diagnosis.affectedHostIDs, [gateway.id])
        XCTAssertEqual(diagnosis.verdict, .localNetworkDown)
        XCTAssertEqual(diagnosis.confidence, .high)
        XCTAssertEqual(diagnosis.faultTier, .localGateway)
        XCTAssertEqual(diagnosis.evidenceNote, "1/1 router / gateway host down")
        assertEvidence(
            diagnosis.tierEvidence,
            equals: [
                (.localGateway, total: 1, healthy: 0, degraded: 0, down: 1),
                (.upstream, total: 1, healthy: 0, degraded: 0, down: 1)
            ]
        )
    }

    func testNetworkPerspectiveDiagnosesUpstreamWhenLocalWorksAndAllRemoteFail() {
        let gateway = HostConfig(id: UUID(), displayName: "Default Gateway", address: "192.168.1.1", thresholds: LatencyThresholds(downAfterFailures: 1))
        let remote = HostConfig(id: UUID(), displayName: "Cloudflare", address: "1.1.1.1", thresholds: LatencyThresholds(downAfterFailures: 1))
        let diagnosis = NetworkPerspectiveDiagnoser().diagnose(
            hosts: [gateway, remote],
            healthByHost: [
                gateway.id: health(for: gateway, statusAfter: [.success(hostID: gateway.id, latency: .milliseconds(3))]),
                remote.id: health(for: remote, statusAfter: [.failure(hostID: remote.id, reason: .timeout)])
            ]
        )

        XCTAssertEqual(diagnosis.scope, .upstream)
        XCTAssertEqual(diagnosis.title, "Upstream path down")
        XCTAssertEqual(diagnosis.affectedHostIDs, [remote.id])
        XCTAssertEqual(diagnosis.verdict, .upstreamDown)
        XCTAssertEqual(diagnosis.confidence, .high)
        XCTAssertEqual(diagnosis.faultTier, .upstream)
        XCTAssertEqual(diagnosis.evidenceNote, "1/1 internet host down")
        assertEvidence(
            diagnosis.tierEvidence,
            equals: [
                (.localGateway, total: 1, healthy: 1, degraded: 0, down: 0),
                (.upstream, total: 1, healthy: 0, degraded: 0, down: 1)
            ]
        )
    }

    func testNetworkPerspectiveDiagnosesISPEdgeWhenExplicitTierFails() {
        let gateway = HostConfig(id: UUID(), displayName: "Default Gateway", address: "192.168.1.1", thresholds: LatencyThresholds(downAfterFailures: 1))
        let isp = HostConfig(id: UUID(), displayName: "ISP Resolver", address: "203.0.113.1", tier: .ispEdge, thresholds: LatencyThresholds(downAfterFailures: 1))
        let upstream = HostConfig(id: UUID(), displayName: "Cloudflare", address: "1.1.1.1", thresholds: LatencyThresholds(downAfterFailures: 1))
        let diagnosis = NetworkPerspectiveDiagnoser().diagnose(
            hosts: [gateway, isp, upstream],
            healthByHost: [
                gateway.id: health(for: gateway, statusAfter: [.success(hostID: gateway.id, latency: .milliseconds(3))]),
                isp.id: health(for: isp, statusAfter: [.failure(hostID: isp.id, reason: .timeout)]),
                upstream.id: health(for: upstream, statusAfter: [.failure(hostID: upstream.id, reason: .timeout)])
            ]
        )

        XCTAssertEqual(diagnosis.scope, .upstream)
        XCTAssertEqual(diagnosis.title, "ISP path down")
        XCTAssertEqual(diagnosis.verdict, .ispPathDown)
        XCTAssertEqual(diagnosis.affectedHostIDs, [isp.id])
        XCTAssertEqual(diagnosis.confidence, .high)
        XCTAssertEqual(diagnosis.faultTier, .ispEdge)
        assertEvidence(
            diagnosis.tierEvidence,
            equals: [
                (.localGateway, total: 1, healthy: 1, degraded: 0, down: 0),
                (.ispEdge, total: 1, healthy: 0, degraded: 0, down: 1),
                (.upstream, total: 1, healthy: 0, degraded: 0, down: 1)
            ]
        )
    }

    func testNetworkPerspectiveDiagnosesIsolatedRemoteFailure() {
        let cloudflare = HostConfig(id: UUID(), displayName: "Cloudflare", address: "cloudflare.example", thresholds: LatencyThresholds(downAfterFailures: 1))
        let google = HostConfig(id: UUID(), displayName: "Google", address: "8.8.8.8", thresholds: LatencyThresholds(downAfterFailures: 1))
        let diagnosis = NetworkPerspectiveDiagnoser().diagnose(
            hosts: [cloudflare, google],
            healthByHost: [
                cloudflare.id: health(for: cloudflare, statusAfter: [.failure(hostID: cloudflare.id, reason: .timeout)]),
                google.id: health(for: google, statusAfter: [.success(hostID: google.id, latency: .milliseconds(18))])
            ]
        )

        XCTAssertEqual(diagnosis.scope, .remoteService)
        XCTAssertEqual(diagnosis.title, "Remote host down")
        XCTAssertEqual(diagnosis.affectedHostIDs, [cloudflare.id])
        XCTAssertEqual(diagnosis.verdict, .remoteServiceDown(hostIDs: [cloudflare.id]))
        XCTAssertEqual(diagnosis.confidence, .high)
        XCTAssertEqual(diagnosis.faultTier, .remoteService)
        assertEvidence(
            diagnosis.tierEvidence,
            equals: [
                (.upstream, total: 1, healthy: 1, degraded: 0, down: 0),
                (.remoteService, total: 1, healthy: 0, degraded: 0, down: 1)
            ]
        )
    }

    func testNetworkPerspectiveUsesTentativeConfidenceForMixedTierEvidence() {
        let gateway = HostConfig(id: UUID(), displayName: "Default Gateway", address: "192.168.1.1", thresholds: LatencyThresholds(downAfterFailures: 1))
        let cloudflare = HostConfig(id: UUID(), displayName: "Cloudflare", address: "1.1.1.1", thresholds: LatencyThresholds(downAfterFailures: 1))
        let google = HostConfig(id: UUID(), displayName: "Google", address: "8.8.8.8", thresholds: LatencyThresholds(downAfterFailures: 1))
        let diagnosis = NetworkPerspectiveDiagnoser().diagnose(
            hosts: [gateway, cloudflare, google],
            healthByHost: [
                gateway.id: health(for: gateway, statusAfter: [.success(hostID: gateway.id, latency: .milliseconds(3))]),
                cloudflare.id: health(for: cloudflare, statusAfter: [.failure(hostID: cloudflare.id, reason: .timeout)]),
                google.id: health(for: google, statusAfter: [.success(hostID: google.id, latency: .milliseconds(18))])
            ]
        )

        XCTAssertEqual(diagnosis.scope, .upstream)
        XCTAssertEqual(diagnosis.title, "Upstream path down")
        XCTAssertEqual(diagnosis.confidence, .tentative)
        XCTAssertEqual(diagnosis.evidenceNote, "1/2 internet hosts down")
        assertEvidence(
            diagnosis.tierEvidence,
            equals: [
                (.localGateway, total: 1, healthy: 1, degraded: 0, down: 0),
                (.upstream, total: 2, healthy: 1, degraded: 0, down: 1)
            ]
        )
    }

    func testNetworkPerspectiveUsesHighConfidenceWhenBothUpstreamDefaultsAreDown() {
        let gateway = HostConfig(id: UUID(), displayName: "Default Gateway", address: "192.168.1.1", thresholds: LatencyThresholds(downAfterFailures: 1))
        let cloudflare = HostConfig(id: UUID(), displayName: "Cloudflare", address: "1.1.1.1", thresholds: LatencyThresholds(downAfterFailures: 1))
        let google = HostConfig(id: UUID(), displayName: "Google", address: "8.8.8.8", thresholds: LatencyThresholds(downAfterFailures: 1))
        let diagnosis = NetworkPerspectiveDiagnoser().diagnose(
            hosts: [gateway, cloudflare, google],
            healthByHost: [
                gateway.id: health(for: gateway, statusAfter: [.success(hostID: gateway.id, latency: .milliseconds(3))]),
                cloudflare.id: health(for: cloudflare, statusAfter: [.failure(hostID: cloudflare.id, reason: .timeout)]),
                google.id: health(for: google, statusAfter: [.failure(hostID: google.id, reason: .timeout)])
            ]
        )

        XCTAssertEqual(diagnosis.scope, .upstream)
        XCTAssertEqual(diagnosis.title, "Upstream path down")
        XCTAssertEqual(diagnosis.confidence, .high)
        XCTAssertEqual(diagnosis.evidenceNote, "2/2 internet hosts down")
        assertEvidence(
            diagnosis.tierEvidence,
            equals: [
                (.localGateway, total: 1, healthy: 1, degraded: 0, down: 0),
                (.upstream, total: 2, healthy: 0, degraded: 0, down: 2)
            ]
        )
    }

    func testNetworkPerspectiveDoesNotTreatSingleTransientFailureAsDown() {
        let gateway = HostConfig(id: UUID(), displayName: "Default Gateway", address: "192.168.1.1")
        let cloudflare = HostConfig(id: UUID(), displayName: "Cloudflare", address: "1.1.1.1")
        let diagnosis = NetworkPerspectiveDiagnoser().diagnose(
            hosts: [gateway, cloudflare],
            healthByHost: [
                gateway.id: health(for: gateway, statusAfter: [.success(hostID: gateway.id, latency: .milliseconds(3))]),
                cloudflare.id: health(for: cloudflare, statusAfter: [.failure(hostID: cloudflare.id, reason: .timeout)])
            ]
        )

        XCTAssertEqual(diagnosis.scope, .partialDegradation)
        XCTAssertEqual(diagnosis.title, "Internet degraded")
        XCTAssertEqual(diagnosis.verdict, .partialDegradation(tier: .upstream))
        XCTAssertEqual(diagnosis.confidence, .tentative)
        assertEvidence(
            diagnosis.tierEvidence,
            equals: [
                (.localGateway, total: 1, healthy: 1, degraded: 0, down: 0),
                (.upstream, total: 1, healthy: 0, degraded: 1, down: 0)
            ]
        )
    }

    func testNetworkPerspectiveSuppressesPathBlameWhenLocalLinkIsDown() {
        let gateway = HostConfig(id: UUID(), displayName: "Default Gateway", address: "192.168.1.1", thresholds: LatencyThresholds(downAfterFailures: 1))
        let cloudflare = HostConfig(id: UUID(), displayName: "Cloudflare", address: "1.1.1.1", thresholds: LatencyThresholds(downAfterFailures: 1))
        let diagnosis = NetworkPerspectiveDiagnoser().diagnose(
            hosts: [gateway, cloudflare],
            healthByHost: [
                gateway.id: health(for: gateway, statusAfter: [.failure(hostID: gateway.id, reason: .timeout)]),
                cloudflare.id: health(for: cloudflare, statusAfter: [.failure(hostID: cloudflare.id, reason: .timeout)])
            ],
            networkStatus: .notConnected
        )

        XCTAssertEqual(diagnosis.scope, .localNetwork)
        XCTAssertEqual(diagnosis.title, "Network disconnected")
        XCTAssertEqual(diagnosis.verdict, .localNetworkDown)
        XCTAssertEqual(diagnosis.confidence, .high)
        XCTAssertEqual(diagnosis.faultTier, .localGateway)
        XCTAssertEqual(diagnosis.evidenceNote, "Not Connected")
        XCTAssertTrue(diagnosis.tierEvidence.isEmpty)
    }

    func testNetworkPerspectiveUsesSystemNoInternetAsTentativeGate() {
        let cloudflare = HostConfig(id: UUID(), displayName: "Cloudflare", address: "1.1.1.1", thresholds: LatencyThresholds(downAfterFailures: 1))
        let diagnosis = NetworkPerspectiveDiagnoser().diagnose(
            hosts: [cloudflare],
            healthByHost: [
                cloudflare.id: health(for: cloudflare, statusAfter: [.failure(hostID: cloudflare.id, reason: .timeout)])
            ],
            networkStatus: .noInternet
        )

        XCTAssertEqual(diagnosis.scope, .upstream)
        XCTAssertEqual(diagnosis.title, "No internet connection")
        XCTAssertEqual(diagnosis.verdict, .upstreamDown)
        XCTAssertEqual(diagnosis.confidence, .tentative)
        XCTAssertEqual(diagnosis.faultTier, .upstream)
        XCTAssertEqual(diagnosis.evidenceNote, "No Internet")
    }

    func testAppStoreFlavorNormalizesUnsupportedICMPHosts() {
        let host = HostConfig(
            displayName: "Router ICMP",
            address: "192.168.1.1",
            method: .icmp,
            port: nil
        )

        let normalized = BuildFlavor.appStore.normalizedHost(host)

        XCTAssertEqual(normalized.id, host.id)
        XCTAssertEqual(normalized.displayName, "Router ICMP")
        XCTAssertEqual(normalized.address, "192.168.1.1")
        XCTAssertEqual(normalized.method, .tcp)
        XCTAssertEqual(normalized.port, 443)
    }

    func testAppStoreFlavorNormalizesDefaultHostMethods() {
        let normalized = BuildFlavor.appStore.normalizedHosts(HostConfig.defaultHosts())

        XCTAssertEqual(normalized.map(\.method), [.tcp, .tcp, .tcp])
        XCTAssertTrue(normalized.allSatisfy { PingMethod.appStoreAvailableCases.contains($0.method) })
    }

    func testDeveloperIDFlavorPreservesICMPHosts() {
        let host = HostConfig(
            displayName: "Router ICMP",
            address: "192.168.1.1",
            method: .icmp,
            port: nil
        )

        XCTAssertEqual(BuildFlavor.developerID.normalizedHost(host), host)
        XCTAssertEqual(BuildFlavor.developerID.normalizedHosts(HostConfig.defaultHosts()).map(\.method), [.icmp, .icmp, .icmp])
    }

    func testDefaultGatewayIntervalIsFiveSeconds() {
        XCTAssertEqual(HostConfig.defaultGatewayHost(address: "192.168.1.1").interval, .seconds(5))
    }

    private func hostWithForeignPresentationValues(
        _ host: HostConfig,
        tier: String,
        notifications: String
    ) throws -> HostConfig {
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(host)) as? [String: Any])
        object["tier"] = tier
        object["notifications"] = notifications
        return try JSONDecoder().decode(HostConfig.self, from: JSONSerialization.data(withJSONObject: object))
    }

    private func health(for host: HostConfig, statusAfter results: [PingResult]) -> HostHealth {
        var health = HostHealth(hostID: host.id, thresholds: host.thresholds)
        for result in results {
            health.ingest(result.withHostMetadata(from: host))
        }
        return health
    }

    private func assertEvidence(
        _ evidence: [NetworkPerspectiveDiagnosis.TierEvidence],
        equals expected: [(tier: NetworkTier, total: Int, healthy: Int, degraded: Int, down: Int)],
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertEqual(evidence.map(\.tier), expected.map(\.tier), file: file, line: line)
        XCTAssertEqual(evidence.map(\.totalCount), expected.map(\.total), file: file, line: line)
        XCTAssertEqual(evidence.map(\.healthyCount), expected.map(\.healthy), file: file, line: line)
        XCTAssertEqual(evidence.map(\.degradedCount), expected.map(\.degraded), file: file, line: line)
        XCTAssertEqual(evidence.map(\.downCount), expected.map(\.down), file: file, line: line)
    }
}

private final class TestMonotonicClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: ContinuousClock.Instant

    init(start: ContinuousClock.Instant = ContinuousClock.now) {
        current = start
    }

    var now: ContinuousClock.Instant {
        lock.withLock { current }
    }

    func advance(by duration: Duration) {
        lock.withLock { current = current.advanced(by: duration) }
    }
}
