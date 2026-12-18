import AppKit
import CoreGraphics
import Foundation
import PingScopeCore
import SwiftUI

struct HostLatencyGraphSeries: Identifiable {
    let host: HostConfig
    let samples: [PingResult]
    let isPrimary: Bool
    let resolvedColor: ResolvedHostDisplayColor

    var id: UUID { host.id }
    var color: Color { resolvedColor.swiftUIColor }

    init(host: HostConfig, samples: [PingResult], isPrimary: Bool) {
        self.host = host
        self.samples = samples
        self.isPrimary = isPrimary
        self.resolvedColor = ResolvedHostDisplayColor(hostID: host.id, displayColor: host.displayColor)
    }
}

extension ResolvedHostDisplayColor {
    var swiftUIColor: Color {
        Color.pingScopeAdaptive(light: components(for: .light), dark: components(for: .dark))
    }
}

struct LatencyGraphPoint {
    let index: Int
    let latencyMilliseconds: Double?
    /// Position as a fraction (0...1) of the shared time window when the
    /// series is time-aligned; nil falls back to index-based positioning.
    let xFraction: Double?

    init(index: Int, latencyMilliseconds: Double?, xFraction: Double? = nil) {
        self.index = index
        self.latencyMilliseconds = latencyMilliseconds
        self.xFraction = xFraction
    }

    func xPosition(sampleCount: Int, width: CGFloat) -> CGFloat {
        if let xFraction {
            return width * CGFloat(xFraction)
        }
        return width * CGFloat(index) / CGFloat(max(sampleCount - 1, 1))
    }
}

struct LatencyGraphSmoothedPathSegment {
    let points: [CGPoint]
    let path: CGPath
}

struct LatencyGraphData {
    let points: [LatencyGraphPoint]
    let scale: LatencyGraphScale
    let sampleCount: Int
    private let latencyCount: Int
    private let renderPointCache = LatencyGraphRenderPointCache()
    private let smoothedPathCache = LatencyGraphSmoothedPathCache()

    init(samples: [PingResult]) {
        var latencyCount = 0
        var maximumLatency: Double?
        var points: [LatencyGraphPoint] = []
        points.reserveCapacity(samples.count)
        for (index, sample) in samples.enumerated() {
            let latency = sample.latency?.milliseconds
            if let latency {
                latencyCount += 1
                maximumLatency = maximumLatency.map { max($0, latency) } ?? latency
            }
            points.append(LatencyGraphPoint(index: index, latencyMilliseconds: latency))
        }
        self.points = points
        self.sampleCount = samples.count
        self.latencyCount = latencyCount
        scale = LatencyGraphScale(maximumMilliseconds: maximumLatency)
    }

    var isEmpty: Bool {
        points.isEmpty
    }

    var hasLatencyData: Bool {
        latencyCount > 0
    }

    func renderPoints(pixelWidth: CGFloat) -> [LatencyGraphPoint] {
        renderPointCache.renderPoints(points: points, pixelWidth: pixelWidth, sampleCount: sampleCount)
    }

    func smoothedPathSegments(
        size: CGSize,
        plotTop: CGFloat = 0,
        plotBottom: CGFloat = 0
    ) -> [LatencyGraphSmoothedPathSegment] {
        smoothedPathCache.segments(
            renderPoints: renderPoints(pixelWidth: size.width),
            sampleCount: sampleCount,
            size: size,
            axisMaximumMilliseconds: scale.axisMaximumMilliseconds,
            plotTop: plotTop,
            plotBottom: plotBottom
        )
    }

    var renderPointCacheEntryCount: Int {
        renderPointCache.entryCount
    }

    var renderPointCacheKeys: Set<Int> {
        renderPointCache.keys
    }
}

struct DrawableHostLatencyGraphSeries {
    let source: HostLatencyGraphSeries
    let points: [LatencyGraphPoint]
    let sampleCount: Int
    private let renderPointCache = LatencyGraphRenderPointCache()
    private let smoothedPathCache = LatencyGraphSmoothedPathCache()

    func renderPoints(pixelWidth: CGFloat) -> [LatencyGraphPoint] {
        renderPointCache.renderPoints(points: points, pixelWidth: pixelWidth, sampleCount: sampleCount)
    }

    func smoothedPathSegments(
        size: CGSize,
        scale: LatencyGraphScale,
        plotTop: CGFloat = 0,
        plotBottom: CGFloat = 0
    ) -> [LatencyGraphSmoothedPathSegment] {
        smoothedPathCache.segments(
            renderPoints: renderPoints(pixelWidth: size.width),
            sampleCount: sampleCount,
            size: size,
            axisMaximumMilliseconds: scale.axisMaximumMilliseconds,
            plotTop: plotTop,
            plotBottom: plotBottom
        )
    }

    var renderPointCacheEntryCount: Int {
        renderPointCache.entryCount
    }

    var renderPointCacheKeys: Set<Int> {
        renderPointCache.keys
    }
}

struct MultiHostLatencyGraphData {
    let drawableSeries: [DrawableHostLatencyGraphSeries]
    let visibleLegendSeries: [HostLatencyGraphSeries]
    let scale: LatencyGraphScale
    private let latencyCount: Int

    init(series: [HostLatencyGraphSeries]) {
        var latencyCount = 0
        var maximumLatency: Double?
        var drawableSeries: [DrawableHostLatencyGraphSeries] = []
        var visibleLegendSeries: [HostLatencyGraphSeries] = []
        visibleLegendSeries.reserveCapacity(4)
        // Shared time domain across every host: series with different sample
        // counts or cadences must align by timestamp, not ordinal position,
        // or overlaid lines/failure marks compare different moments.
        let allTimestamps = series.flatMap(\.samples).map(\.timestamp)
        let earliest = allTimestamps.min()
        let timeSpan = earliest.flatMap { start in
            allTimestamps.max().map { $0.timeIntervalSince(start) }
        }.flatMap { $0 > 0 ? $0 : nil }
        for hostSeries in series {
            var points: [LatencyGraphPoint] = []
            points.reserveCapacity(hostSeries.samples.count)
            for (index, sample) in hostSeries.samples.enumerated() {
                let latency = sample.latency?.milliseconds
                if let latency {
                    latencyCount += 1
                    maximumLatency = maximumLatency.map { max($0, latency) } ?? latency
                }
                let xFraction = earliest.flatMap { start -> Double? in
                    guard let timeSpan else { return nil }
                    let fraction = sample.timestamp.timeIntervalSince(start) / timeSpan
                    return min(max(fraction, 0), 1)
                }
                points.append(LatencyGraphPoint(index: index, latencyMilliseconds: latency, xFraction: xFraction))
            }
            // Fully-failed series must still be drawn: their line is a no-op but
            // the primary host's failure marks are exactly what an outage looks
            // like. Only a series with no samples at all has nothing to render.
            if !points.isEmpty {
                drawableSeries.append(DrawableHostLatencyGraphSeries(source: hostSeries, points: points, sampleCount: hostSeries.samples.count))
                if visibleLegendSeries.count < 4 {
                    visibleLegendSeries.append(hostSeries)
                }
            }
        }
        self.drawableSeries = drawableSeries
        self.visibleLegendSeries = visibleLegendSeries
        self.latencyCount = latencyCount
        scale = LatencyGraphScale(maximumMilliseconds: maximumLatency)
    }

    var isEmpty: Bool {
        drawableSeries.isEmpty
    }

    var hasLatencyData: Bool {
        latencyCount > 0
    }
}

private struct LatencyGraphPointBucket {
    private var minLatencyPoint: LatencyGraphPoint?
    private var maxLatencyPoint: LatencyGraphPoint?
    private var latestLatencyPoint: LatencyGraphPoint?
    private var latestFailurePoint: LatencyGraphPoint?

    mutating func append(_ point: LatencyGraphPoint) {
        guard let latency = point.latencyMilliseconds else {
            latestFailurePoint = point
            return
        }
        if minLatencyPoint?.latencyMilliseconds.map({ latency < $0 }) ?? true {
            minLatencyPoint = point
        }
        if maxLatencyPoint?.latencyMilliseconds.map({ latency > $0 }) ?? true {
            maxLatencyPoint = point
        }
        latestLatencyPoint = point
    }

    var points: [LatencyGraphPoint] {
        var selected: [LatencyGraphPoint] = []
        selected.reserveCapacity(4)
        append(latestFailurePoint, to: &selected)
        append(minLatencyPoint, to: &selected)
        append(maxLatencyPoint, to: &selected)
        append(latestLatencyPoint, to: &selected)
        selected.sort { $0.index < $1.index }
        return selected
    }

    private func append(_ point: LatencyGraphPoint?, to selected: inout [LatencyGraphPoint]) {
        guard let point, !selected.contains(where: { $0.index == point.index }) else { return }
        selected.append(point)
    }
}

private final class LatencyGraphRenderPointCache {
    private let maximumEntryCount = 4
    private let lock = NSLock()
    private var cache: [Int: [LatencyGraphPoint]] = [:]
    private var recentKeys: [Int] = []

    var entryCount: Int {
        lock.withLock { cache.count }
    }

    var keys: Set<Int> {
        lock.withLock { Set(cache.keys) }
    }

    func renderPoints(points: [LatencyGraphPoint], pixelWidth: CGFloat, sampleCount: Int) -> [LatencyGraphPoint] {
        lock.withLock {
            let pixelColumns = Swift.max(Int(pixelWidth.rounded(.up)), 1)
            if let cached = cache[pixelColumns] {
                markRecentlyUsed(pixelColumns)
                return cached
            }
            let renderPoints = points.downsampled(toPixelColumns: pixelColumns, sampleCount: sampleCount)
            cache[pixelColumns] = renderPoints
            markRecentlyUsed(pixelColumns)
            evictIfNeeded()
            return renderPoints
        }
    }

    private func markRecentlyUsed(_ key: Int) {
        recentKeys.removeAll { $0 == key }
        recentKeys.append(key)
    }

    private func evictIfNeeded() {
        while recentKeys.count > maximumEntryCount {
            let evicted = recentKeys.removeFirst()
            cache.removeValue(forKey: evicted)
        }
    }
}

private final class LatencyGraphSmoothedPathCache {
    private struct Key: Hashable {
        let width: UInt64
        let height: UInt64
        let axisMaximum: UInt64
        let plotTop: UInt64
        let plotBottom: UInt64

        init(
            size: CGSize,
            axisMaximumMilliseconds: Double,
            plotTop: CGFloat,
            plotBottom: CGFloat
        ) {
            width = Double(size.width).bitPattern
            height = Double(size.height).bitPattern
            axisMaximum = axisMaximumMilliseconds.bitPattern
            self.plotTop = Double(plotTop).bitPattern
            self.plotBottom = Double(plotBottom).bitPattern
        }
    }

    private let maximumEntryCount = 4
    private let lock = NSLock()
    private var cache: [Key: [LatencyGraphSmoothedPathSegment]] = [:]
    private var recentKeys: [Key] = []

    func segments(
        renderPoints: @autoclosure () -> [LatencyGraphPoint],
        sampleCount: Int,
        size: CGSize,
        axisMaximumMilliseconds: Double,
        plotTop: CGFloat,
        plotBottom: CGFloat
    ) -> [LatencyGraphSmoothedPathSegment] {
        let key = Key(
            size: size,
            axisMaximumMilliseconds: axisMaximumMilliseconds,
            plotTop: plotTop,
            plotBottom: plotBottom
        )
        if let cached = lock.withLock({ cachedSegments(for: key) }) {
            return cached
        }

        let evaluatedPoints = renderPoints()
        return lock.withLock {
            if let cached = cachedSegments(for: key) {
                return cached
            }

            let plotHeight = max(size.height - plotTop - plotBottom, 1)
            var pointSegments: [[CGPoint]] = []
            var current: [CGPoint] = []
            for pointValue in evaluatedPoints {
                let x = pointValue.xPosition(sampleCount: sampleCount, width: size.width)
                guard let latency = pointValue.latencyMilliseconds else {
                    if !current.isEmpty {
                        pointSegments.append(current)
                        current.removeAll(keepingCapacity: true)
                    }
                    continue
                }
                let normalized = min(latency / axisMaximumMilliseconds, 1)
                let y = plotTop + plotHeight - plotHeight * CGFloat(normalized)
                current.append(CGPoint(x: x, y: y))
            }
            if !current.isEmpty {
                pointSegments.append(current)
            }

            let segments = pointSegments.map { points in
                LatencyGraphSmoothedPathSegment(
                    points: points,
                    path: LatencyCurve.smoothedPath(points: points, closed: false)
                )
            }
            cache[key] = segments
            markRecentlyUsed(key)
            evictIfNeeded()
            return segments
        }
    }

    private func cachedSegments(for key: Key) -> [LatencyGraphSmoothedPathSegment]? {
        guard let cached = cache[key] else { return nil }
        markRecentlyUsed(key)
        return cached
    }

    private func markRecentlyUsed(_ key: Key) {
        recentKeys.removeAll { $0 == key }
        recentKeys.append(key)
    }

    private func evictIfNeeded() {
        while recentKeys.count > maximumEntryCount {
            let evicted = recentKeys.removeFirst()
            cache.removeValue(forKey: evicted)
        }
    }
}

private extension Array where Element == LatencyGraphPoint {
    func downsampled(toPixelColumns pixelColumns: Int, sampleCount: Int) -> [LatencyGraphPoint] {
        guard count > pixelColumns * 2, sampleCount > 1 else { return self }

        var buckets = Swift.Array(repeating: LatencyGraphPointBucket(), count: pixelColumns)
        for point in self {
            // Time-aligned points must be bucketed by their time fraction so
            // representative picks land in the pixel column they render in.
            let normalized: CGFloat
            if let xFraction = point.xFraction {
                normalized = CGFloat(xFraction)
            } else {
                normalized = CGFloat(point.index) / CGFloat(Swift.max(sampleCount - 1, 1))
            }
            let bucketIndex = Swift.min(
                Swift.max(Int((normalized * CGFloat(pixelColumns - 1)).rounded(.down)), 0),
                pixelColumns - 1
            )
            buckets[bucketIndex].append(point)
        }
        return buckets.flatMap { $0.points }
    }
}
