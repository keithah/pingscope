import XCTest
@testable import PingScopeCore
@testable import PingScopeHistoryKit

final class PingScopeIOSHistoryPresentationTests: XCTestCase {
    func testHistoryRangesExposeRawValuesDurationsCutoffsAndQueryLimits() {
        let end = Date(timeIntervalSince1970: 4_000_000)

        XCTAssertEqual(HistoryRange.allCases.map(\.rawValue), ["1H", "4H", "12H", "24H", "7D", "14D", "30D"])
        XCTAssertEqual(HistoryRange.allCases.map(\.duration), [3_600, 14_400, 43_200, 86_400, 604_800, 1_209_600, 2_592_000])
        XCTAssertEqual(HistoryRange.allCases.map { $0.cutoff(endingAt: end) }, HistoryRange.allCases.map { end.addingTimeInterval(-$0.duration) })
        XCTAssertEqual(HistoryRange.allCases.map(\.queryLimit), [2_500, 8_000, 25_000, 50_000, 50_000, 50_000, 50_000])
        XCTAssertEqual(HistoryRange.allCases.map(\.usesLongRangeReduction), [false, false, false, false, true, true, true])
        XCTAssertEqual(HistoryRange.defaultValue, .h24)
    }

    func testHistoryMetricsHandlesEmptyAndSingleSampleWindows() {
        let empty = HistoryMetrics(samples: [])
        XCTAssertNil(empty.averageMilliseconds)
        XCTAssertNil(empty.p95Milliseconds)
        XCTAssertNil(empty.minimumMilliseconds)
        XCTAssertNil(empty.maximumMilliseconds)
        XCTAssertEqual(empty.lossPercent, 0)
        XCTAssertEqual(empty.outageCount, 0)
        XCTAssertEqual(empty.uptimePercent, 100)

        let single = HistoryMetrics(samples: [success(at: 0, latency: 12)])
        XCTAssertEqual(single.averageMilliseconds, 12)
        XCTAssertEqual(single.p95Milliseconds, 12)
        XCTAssertEqual(single.minimumMilliseconds, 12)
        XCTAssertEqual(single.maximumMilliseconds, 12)
        XCTAssertEqual(single.lossPercent, 0)
        XCTAssertEqual(single.outageCount, 0)
        XCTAssertEqual(single.uptimePercent, 100)
    }

    func testHistoryMetricsUsesNearestRankP95AndCountsChronologicalFailureRuns() {
        var samples = (1...20).map { success(at: TimeInterval($0), latency: Double($0)) }
        samples += [failure(at: 31), failure(at: 30), success(at: 32, latency: 5), failure(at: 33)]

        let metrics = HistoryMetrics(samples: samples)

        XCTAssertEqual(metrics.p95Milliseconds, 19)
        XCTAssertEqual(metrics.outageCount, 2)
        XCTAssertEqual(metrics.lossPercent, 12.5)
        XCTAssertEqual(metrics.uptimePercent, 87.5)
    }

    func testHistoryMetricsP95IgnoresFailedLatencies() {
        let failedWithLatency = PingResult(
            hostID: Self.hostID,
            timestamp: date(2),
            latency: .milliseconds(9_000),
            failureReason: .timeout
        )
        let metrics = HistoryMetrics(samples: [success(at: 1, latency: 10), failedWithLatency, success(at: 4, latency: 20)])

        XCTAssertEqual(metrics.p95Milliseconds, 20)
    }

    func testHistoryMetricsClampsUptimeAtZero() {
        let telemetry = StarlinkTelemetry(popPingDropRate: 2)
        let sample = PingResult.failure(
            hostID: Self.hostID,
            reason: .timeout,
            timestamp: date(0),
            metadata: ProbeMetadata(starlink: telemetry)
        )

        XCTAssertEqual(HistoryMetrics(samples: [sample]).uptimePercent, 0)
    }

    func testHistoryNominalIntervalUsesLowerMiddlePositiveDelta() {
        let samples = [success(at: 30, latency: 1), success(at: 0, latency: 1), success(at: 10, latency: 1), success(at: 50, latency: 1), success(at: 80, latency: 1)]

        XCTAssertEqual(HistorySession.nominalInterval(samples: samples), 20)
    }

    func testHistoryNominalIntervalFallsBackWithFewerThanTwoPositiveDeltas() {
        XCTAssertEqual(HistorySession.nominalInterval(samples: []), 60)
        XCTAssertEqual(HistorySession.nominalInterval(samples: [success(at: 0, latency: 1)]), 60)
        XCTAssertEqual(HistorySession.nominalInterval(samples: [success(at: 0, latency: 1), success(at: 10, latency: 1)]), 60)
    }

    func testHistorySessionizationUsesStrictGapBoundaryAndStableChronologicalOrder() {
        let equalFirst = success(at: 0, latency: 11)
        let equalSecond = success(at: 0, latency: 12)
        let boundarySample = success(at: 140, latency: 14)
        let samples = [success(at: 261, latency: 15), equalFirst, success(at: 10, latency: 13), boundarySample, equalSecond, success(at: 20, latency: 13)]

        let sessions = HistorySession.sessionize(samples)

        XCTAssertEqual(sessions.count, 2)
        XCTAssertEqual(sessions[0].samples.map(\.id), [equalFirst.id, equalSecond.id, samples[2].id, samples[5].id, boundarySample.id])
        XCTAssertEqual(sessions[0].startDate, date(0))
        XCTAssertEqual(sessions[0].endDate, date(140))
        XCTAssertEqual(sessions[1].startDate, date(261))
    }

    func testHistorySessionIncludesMetricsBoundedSparklineAndRedOutageStatus() {
        var samples = (0..<100).map { success(at: Double($0), latency: Double($0 + 1)) }
        samples[50] = failure(at: 50)

        let session = try! XCTUnwrap(HistorySession.sessionize(samples, sparklineLimit: 20).first)

        XCTAssertEqual(session.samples.count, 100)
        XCTAssertLessThanOrEqual(session.sparklineSamples.count, 20)
        XCTAssertEqual(session.metrics.outageCount, 1)
        XCTAssertTrue(session.hasOutage)
        XCTAssertEqual(session.status, .down)
    }

    func testSessionAndNetworkSparklinesPreserveRecordedEndpointsAndInteriorEvents() throws {
        for includesFailures in [false, true] {
            let samples = (0..<1_200).map { index -> PingResult in
                switch index % 60 {
                case 1: success(at: Double(index), latency: 1)
                case 2: success(at: Double(index), latency: 900)
                case 3 where includesFailures: failure(at: Double(index))
                default: success(at: Double(index), latency: 50)
                }
            }
            let session = try XCTUnwrap(HistorySession.sessionize(samples, sparklineLimit: 60).first)
            let card = try XCTUnwrap(HistoryNetworkPresentation(samples: samples).cards.first)

            for (path, sparkline) in [("session", session.sparklineSamples), ("network", card.sparklineSamples)] {
                XCTAssertEqual(sparkline.first?.id, samples.first?.id, "\(path) must start at the recorded boundary")
                XCTAssertEqual(sparkline.last?.id, samples.last?.id, "\(path) must reach the newest recorded sample")
                XCTAssertLessThanOrEqual(sparkline.count, 60, path)
                XCTAssertEqual(Set(sparkline.map(\.id)).count, sparkline.count, path)
                XCTAssertEqual(sparkline.map(\.timestamp), sparkline.map(\.timestamp).sorted(), path)
                XCTAssertTrue(sparkline.contains { $0.latency?.milliseconds == 1 }, path)
                XCTAssertTrue(sparkline.contains { $0.latency?.milliseconds == 900 }, path)
                XCTAssertEqual(sparkline.contains { !$0.isSuccess }, includesFailures, path)
            }
        }
    }

    func testSparklineEndpointReservationHonorsSmallAndRemainderLimits() throws {
        var samples = (0..<100).map { success(at: Double($0), latency: 50) }
        samples[1] = success(at: 1, latency: 1)
        samples[2] = success(at: 2, latency: 900)
        samples[3] = failure(at: 3)
        for limit in 0...8 {
            let session = try XCTUnwrap(HistorySession.sessionize(samples, sparklineLimit: limit).first)
            let sparkline = session.sparklineSamples
            XCTAssertLessThanOrEqual(sparkline.count, limit, "limit \(limit)")
            XCTAssertEqual(Set(sparkline.map(\.id)).count, sparkline.count, "limit \(limit)")
            if limit == 0 {
                XCTAssertTrue(sparkline.isEmpty)
            } else {
                XCTAssertEqual(sparkline.first?.id, samples.first?.id, "limit \(limit)")
                if limit >= 2 {
                    XCTAssertEqual(sparkline.last?.id, samples.last?.id, "limit \(limit)")
                }
            }
        }
    }

    func testHistorySessionIdentityComesFromFirstChronologicalSample() throws {
        let firstID = UUID(uuidString: "10000000-0000-0000-0000-000000000001")!
        let first = PingResult(
            id: firstID,
            hostID: Self.hostID,
            timestamp: date(10),
            latency: .milliseconds(10),
            failureReason: nil
        )
        let later = success(at: 20, latency: 20)

        let session = try XCTUnwrap(HistorySession.sessionize([later, first]).first)
        let presentation = PingScopeIOSHistorySessionPresentation(session: session)

        XCTAssertEqual(session.id, firstID)
        XCTAssertEqual(presentation.id, firstID)
        XCTAssertEqual(HistorySession.sessionize([later, first]).first?.id, firstID)
    }

    func testHistoryChartReductionCreatesBoundedOrderedBucketsAndRetainsStatistics() {
        let samples = (0..<2_000).map { success(at: Double($0), latency: Double(($0 % 4) + 10)) }

        let reduction = HistoryChartReduction(samples: samples, maximumBucketCount: 500)

        XCTAssertEqual(reduction.buckets.count, 500)
        XCTAssertEqual(reduction.buckets.first?.minimum?.latencyMilliseconds, 10)
        XCTAssertEqual(reduction.buckets.first?.average?.latencyMilliseconds, 11.5)
        XCTAssertEqual(reduction.buckets.first?.maximum?.latencyMilliseconds, 13)
        XCTAssertEqual(reduction.buckets.map(\.timestamp), reduction.buckets.map(\.timestamp).sorted())
        XCTAssertEqual(reduction.averageLinePoints.count, 500)
    }

    func testHistoryChartReductionRepresentsEveryFailureBearingBucketWithinCap() {
        var samples = (0..<2_000).map { success(at: Double($0), latency: 20) }
        for index in stride(from: 0, to: samples.count, by: 3) {
            samples[index] = failure(at: Double(index))
        }

        let reduction = HistoryChartReduction(samples: samples, maximumBucketCount: 500)

        XCTAssertLessThanOrEqual(reduction.buckets.count, 500)
        XCTAssertEqual(reduction.buckets.reduce(0) { $0 + $1.failureCount }, samples.filter { !$0.isSuccess }.count)
        XCTAssertTrue(reduction.buckets.filter { $0.failureCount > 0 }.allSatisfy { $0.failureRepresentative != nil })
    }

    func testHistoryChartReductionStableSortsEqualTimestamps() {
        let first = success(at: 1, latency: 1)
        let second = failure(at: 1)
        let third = success(at: 1, latency: 3)

        let reduction = HistoryChartReduction(samples: [first, second, third], maximumBucketCount: 3)

        XCTAssertEqual(reduction.buckets.compactMap(\.sourceRepresentativeID), [first.id, second.id, third.id])
    }

    func testHistoryGraphDataAcceptsExplicitWindow() {
        let start = date(100)
        let end = date(200)
        let data = PingScopeIOSLatencyGraphData(
            samples: [success(at: 99, latency: 1), success(at: 100, latency: 2), success(at: 200, latency: 3), success(at: 201, latency: 4)],
            startDate: start,
            endDate: end
        )

        XCTAssertEqual(data.startDate, start)
        XCTAssertEqual(data.endDate, end)
        XCTAssertEqual(data.points.map(\.latencyMilliseconds), [2, 3])
    }

    func testLiveGraphDataDownsamplesToPixelColumnsWhilePreservingEndpointsAndExtremes() {
        var samples: [PingResult] = []
        samples.reserveCapacity(5_000)
        for index in 0..<5_000 {
            let latency = index == 2_500 ? 900.0 : Double(10 + index % 20)
            samples.append(success(at: Double(index), latency: latency))
        }

        let data = PingScopeIOSLatencyGraphData(
            samples: samples,
            startDate: date(0),
            endDate: date(4_999)
        )

        XCTAssertLessThanOrEqual(data.points.count, 1_024)
        XCTAssertEqual(data.points.first?.timestamp, date(0))
        XCTAssertEqual(data.points.last?.timestamp, date(4_999))
        XCTAssertEqual(data.points.map { $0.latencyMilliseconds }.max(), 900)
        XCTAssertEqual(data.scale.axisMaximumMilliseconds, LatencyGraphScale(maximumMilliseconds: 900).axisMaximumMilliseconds)
    }

    func testHistoryPresentationShowsMonitoringFirstEmptyStateWithoutFabricatedMetrics() {
        let result = PingScopeIOSHistoryLoadResult(
            hostID: Self.hostID,
            range: .h24,
            cutoff: date(0),
            endingAt: date(86_400),
            samples: [],
            chartReduction: HistoryChartReduction(samples: []),
            isCollecting: false
        )

        let presentation = PingScopeIOSHistoryPresentation(loadResult: result)

        XCTAssertEqual(presentation.emptyState?.title, "Start monitoring to build history")
        XCTAssertEqual(presentation.emptyState?.message, "Latency trends and sessions will appear here as samples are collected.")
        XCTAssertEqual(presentation.statistics.map(\.value), ["--", "--", "0%", "0"])
        XCTAssertTrue(presentation.sessions.isEmpty)
        XCTAssertTrue(presentation.graphData.points.isEmpty)
    }

    func testHistoryPresentationFormatsStatisticsAndCollectingState() {
        let samples = [
            success(at: 1_000, latency: 10),
            success(at: 1_010, latency: 20),
            failure(at: 1_020),
            success(at: 1_030, latency: 30),
        ]
        let result = PingScopeIOSHistoryLoadResult(
            hostID: Self.hostID,
            range: .h1,
            cutoff: date(0),
            endingAt: date(3_600),
            samples: samples,
            chartReduction: HistoryChartReduction(samples: samples),
            isCollecting: true
        )

        let presentation = PingScopeIOSHistoryPresentation(loadResult: result)

        XCTAssertEqual(presentation.statistics.map(\.label), ["Avg", "p95", "Loss", "Outages"])
        XCTAssertEqual(presentation.statistics.map(\.value), ["20 ms", "30 ms", "25%", "1"])
        XCTAssertEqual(presentation.collectingText, "Collecting data for the full 1H window")
        XCTAssertNil(presentation.emptyState)
        XCTAssertEqual(presentation.graphData.startDate, date(0))
        XCTAssertEqual(presentation.graphData.endDate, date(3_600))
    }

    func testHistoryPresentationSessionRowsUseOutageStatusAndMonospacedAverageValue() throws {
        let samples = [
            success(at: 0, latency: 12),
            failure(at: 10),
            success(at: 20, latency: 18),
            success(at: 200, latency: 140),
        ]
        let result = PingScopeIOSHistoryLoadResult(
            hostID: Self.hostID,
            range: .h1,
            cutoff: date(0),
            endingAt: date(3_600),
            samples: samples,
            chartReduction: HistoryChartReduction(samples: samples),
            isCollecting: false
        )

        let presentation = PingScopeIOSHistoryPresentation(loadResult: result)

        XCTAssertEqual(presentation.sessions.count, 2)
        XCTAssertEqual(presentation.sessions[0].status, .down)
        XCTAssertEqual(presentation.sessions[0].averageText, "15 ms")
        XCTAssertEqual(presentation.sessions[1].status, .degraded)
        XCTAssertEqual(presentation.sessions[1].averageText, "140 ms")
        XCTAssertFalse(presentation.sessions[0].graphData.points.isEmpty)
    }

    func testHistoryGraphPresentationPreservesExtremaAndFailureRepresentativesForRendering() throws {
        let samples = [
            success(at: 10, latency: 10),
            success(at: 20, latency: 100),
            failure(at: 30),
        ]
        let reduction = HistoryChartReduction(samples: samples, maximumBucketCount: 1)
        let loadResult = PingScopeIOSHistoryLoadResult(
            hostID: Self.hostID,
            range: .d7,
            cutoff: date(0),
            endingAt: date(604_800),
            samples: samples,
            chartReduction: reduction,
            isCollecting: true
        )
        let graph = PingScopeIOSHistoryPresentation(loadResult: loadResult).graphPresentation

        let bucket = try XCTUnwrap(graph.buckets.first)
        XCTAssertEqual(bucket.minimumMilliseconds, 10)
        XCTAssertEqual(bucket.averageMilliseconds, 55)
        XCTAssertEqual(bucket.maximumMilliseconds, 100)
        XCTAssertEqual(bucket.failureCount, 1)
        XCTAssertEqual(graph.failureMarkers.map(\.timestamp), [date(30)])
        XCTAssertGreaterThanOrEqual(graph.scale.axisMaximumMilliseconds, 100)
        XCTAssertEqual(graph.extremaBand.count, 1)
    }

    func testHistoryGraphPresentationBreaksAverageLineAcrossFailureOnlyBucket() {
        let samples = [
            success(at: 10, latency: 10),
            failure(at: 20),
            success(at: 30, latency: 30),
        ]
        let reduction = HistoryChartReduction(samples: samples, maximumBucketCount: 3)
        let graph = PingScopeIOSHistoryGraphPresentation(reduction: reduction)

        XCTAssertEqual(graph.averageLineSegments.map(\.count), [1, 1])
        XCTAssertEqual(graph.failureMarkers.count, 1)
    }

    func testSparklineSamplerKeepsRequestedResolutionAndFailureExtremes() {
        let successes = (0..<60).map { index in
            success(at: Double(index), latency: Double(index % 7 + 1))
        }
        let downsampled = minMaxBoundedSamples(successes, limit: 20)
        XCTAssertEqual(downsampled.count, 20, "all-success buckets must not waste a third of the requested points")
        XCTAssertEqual(downsampled.map(\.timestamp), downsampled.map(\.timestamp).sorted())
        XCTAssertEqual(Set(downsampled.map(\.id)).count, downsampled.count)
        XCTAssertEqual(downsampled.map(\.latency).compactMap { $0?.milliseconds }.min(), 1)
        XCTAssertEqual(downsampled.map(\.latency).compactMap { $0?.milliseconds }.max(), 7)

        let failureSample = failure(at: 35)
        var mixed = successes
        mixed[35] = failureSample
        let mixedDownsampled = minMaxBoundedSamples(mixed, limit: 20)
        XCTAssertLessThanOrEqual(mixedDownsampled.count, 20)
        XCTAssertTrue(mixedDownsampled.contains { $0.id == failureSample.id }, "a failure pick must survive downsampling")

        // Repeated failure/success/failure... pattern: every bucket needs
        // three picks, so scaling must keep ~limit points instead of
        // collapsing the bucket count to one.
        var repeated: [PingResult] = []
        for index in 0..<600 {
            switch index % 3 {
            case 0:
                repeated.append(failure(at: Double(index)))
            case 1:
                repeated.append(success(at: Double(index), latency: 10))
            default:
                repeated.append(success(at: Double(index), latency: 100))
            }
        }
        let repeatedDownsampled = minMaxBoundedSamples(repeated, limit: 60)
        XCTAssertLessThanOrEqual(repeatedDownsampled.count, 60)
        XCTAssertGreaterThanOrEqual(repeatedDownsampled.count, 50)
        XCTAssertGreaterThanOrEqual(repeatedDownsampled.filter { !$0.isSuccess }.count, 10)
    }

    func testSparklineSamplerPreservesFirstAndLastSamplesWithinLimit() {
        let samples = (0..<3_600).map { index in
            success(at: Double(index), latency: Double(index % 11 + 1))
        }

        let downsampled = minMaxBoundedSamples(samples, limit: 60)

        XCTAssertLessThanOrEqual(downsampled.count, 60)
        XCTAssertEqual(downsampled.first?.id, samples.first?.id)
        XCTAssertEqual(downsampled.last?.id, samples.last?.id)
        XCTAssertEqual(downsampled.map(\.timestamp), downsampled.map(\.timestamp).sorted())
    }

    func testTwoBucketChartKeeps150SecondCadenceConnectedLikeSessionization() {
        let samples = [success(at: 0, latency: 20), success(at: 150, latency: 20)]
        let graph = PingScopeIOSHistoryGraphPresentation(
            reduction: HistoryChartReduction(samples: samples, maximumBucketCount: 2)
        )

        XCTAssertEqual(HistorySession.sessionize(samples).count, 1)
        XCTAssertEqual(graph.averageLineSegments.map(\.count), [2])
    }

    func testHistoryGraphPresentationKeepsContinuousSlowerCadenceBucketsConnected() {
        // 800 one-second samples followed by 200 five-second samples, reduced
        // to 10 buckets of 100. The slower buckets span ~495s (over the 300s
        // gap threshold) but contain no internal pause: every sample gap is
        // 5s, so the line must stay one connected segment.
        var samples = (0..<800).map { success(at: Double($0), latency: 20) }
        samples += (0..<200).map { success(at: 800 + Double($0) * 5, latency: 20) }
        let graph = PingScopeIOSHistoryGraphPresentation(
            reduction: HistoryChartReduction(samples: samples, maximumBucketCount: 10)
        )

        XCTAssertEqual(graph.averageLineSegments.map(\.count), [10])
        XCTAssertEqual(graph.extremaBandSegments.map(\.count), [10])
    }

    func testHistoryGraphPresentationUsesLowerMedianForOutlierPauseThreshold() {
        let samples = [
            success(at: 0, latency: 20),
            success(at: 1, latency: 20),
            success(at: 3_600, latency: 20),
        ]
        let graph = PingScopeIOSHistoryGraphPresentation(
            reduction: HistoryChartReduction(samples: samples, maximumBucketCount: 3)
        )

        XCTAssertEqual(HistorySession.sessionize(samples).count, 2)
        XCTAssertEqual(graph.averageLineSegments.map(\.count), [2, 1])
    }

    func testHistoryGraphPresentationBreaksLineForPauseInsideDownsampledBucket() {
        // 20 samples in 10 buckets (2 per bucket): a 15-minute pause falls
        // between the two samples of bucket 5. The pause is inside a bucket,
        // so the inter-bucket gap check alone would draw straight through it.
        let times: [TimeInterval] = [
            0, 10, 20, 30, 40, 50, 60, 70, 80, 90,
            100, 1_000,
            1_010, 1_020, 1_030, 1_040, 1_050, 1_060, 1_070, 1_080,
        ]
        let samples = times.map { success(at: $0, latency: 20) }
        let reduction = HistoryChartReduction(samples: samples, maximumBucketCount: 10)
        let graph = PingScopeIOSHistoryGraphPresentation(reduction: reduction)

        XCTAssertEqual(graph.averageLineSegments.map(\.count), [5, 1, 4])
        XCTAssertEqual(graph.extremaBandSegments.map(\.count), [5, 1, 4])
        XCTAssertEqual(
            graph.averageLineSegments.flatMap { $0 }.count,
            10,
            "the gap-spanning bucket's own value must stay in the graph"
        )
    }

    func testHistorySessionStatusUsesInjectedHostThresholds() throws {
        let samples = [success(at: 0, latency: 40), success(at: 10, latency: 50)]

        let strict = try XCTUnwrap(HistorySession.sessionize(
            samples,
            thresholds: LatencyThresholds(degradedMilliseconds: 20)
        ).first)
        let tolerant = try XCTUnwrap(HistorySession.sessionize(
            samples,
            thresholds: LatencyThresholds(degradedMilliseconds: 100)
        ).first)

        XCTAssertEqual(strict.status, .degraded)
        XCTAssertEqual(tolerant.status, .healthy)

        let loadResult = PingScopeIOSHistoryLoadResult(
            hostID: Self.hostID,
            range: .h1,
            cutoff: date(0),
            endingAt: date(3_600),
            samples: samples,
            chartReduction: HistoryChartReduction(samples: samples),
            isCollecting: false
        )
        XCTAssertEqual(
            PingScopeIOSHistoryPresentation(
                loadResult: loadResult,
                thresholds: LatencyThresholds(degradedMilliseconds: 20)
            ).sessions.first?.status,
            .degraded
        )
        XCTAssertEqual(
            PingScopeIOSHistoryPresentation(
                loadResult: loadResult,
                thresholds: LatencyThresholds(degradedMilliseconds: 100)
            ).sessions.first?.status,
            .healthy
        )
    }

    func testHistoryEndpointLabelStyleUsesTimesIntradayAndCompactDatesForLongRanges() {
        XCTAssertEqual(HistoryRange.h1.endpointLabelStyle, .time)
        XCTAssertEqual(HistoryRange.h24.endpointLabelStyle, .compactDateTime)
        XCTAssertEqual(HistoryRange.d7.endpointLabelStyle, .compactDateTime)
        XCTAssertEqual(HistoryRange.d14.endpointLabelStyle, .compactDate)
        XCTAssertEqual(HistoryRange.d30.endpointLabelStyle, .compactDate)
    }

    func testHistoryPresentationResolverHidesSuspendedOldHostAndRangeResults() {
        let oldSelection = PingScopeIOSHistorySelection(hostID: UUID(), range: .h1)
        let newSelection = PingScopeIOSHistorySelection(hostID: UUID(), range: .d7)
        let oldPresentation = PingScopeIOSHistoryPresentation(loadResult: nil)
        let published = PingScopeIOSHistoryPresentationState.loaded(
            selection: oldSelection,
            presentation: oldPresentation
        )

        XCTAssertEqual(
            PingScopeIOSHistoryPresentationResolver.resolve(published, for: newSelection),
            .loading
        )
        XCTAssertEqual(
            PingScopeIOSHistoryPresentationResolver.resolve(published, for: oldSelection),
            .content(oldPresentation)
        )
        XCTAssertEqual(
            PingScopeIOSHistoryPresentationResolver.resolve(.loading(selection: newSelection), for: newSelection),
            .loading
        )
    }

    private static let hostID = UUID(uuidString: "11111111-1111-1111-1111-111111111111")!

    private func date(_ seconds: TimeInterval) -> Date {
        Date(timeIntervalSince1970: seconds)
    }

    private func success(at seconds: TimeInterval, latency: Double) -> PingResult {
        PingResult.success(hostID: Self.hostID, latency: .milliseconds(latency), timestamp: date(seconds))
    }

    private func failure(at seconds: TimeInterval) -> PingResult {
        PingResult.failure(hostID: Self.hostID, reason: .timeout, timestamp: date(seconds))
    }
}
