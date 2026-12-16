import CoreGraphics
@testable import PingScope
@testable import PingScopeCore
import XCTest

final class LatencyCurveTests: XCTestCase {
    func testMultiHostSeriesAlignByTimestampNotIndex() {
        let start = Date(timeIntervalSince1970: 1_000)
        func sample(_ offset: Double) -> PingResult {
            .success(hostID: UUID(), latency: .milliseconds(20), timestamp: start.addingTimeInterval(offset))
        }
        let early = HostLatencyGraphSeries(
            host: HostConfig(displayName: "Early", address: "early.example"),
            samples: [sample(0), sample(10), sample(20)],
            isPrimary: true
        )
        let late = HostLatencyGraphSeries(
            host: HostConfig(displayName: "Late", address: "late.example"),
            samples: [sample(10), sample(20)],
            isPrimary: false
        )

        let data = MultiHostLatencyGraphData(series: [early, late])
        let earlyPoints = data.drawableSeries[0].points
        let latePoints = data.drawableSeries[1].points

        // Shared domain is t=0...20: a sample at t=10 sits at fraction 0.5
        // for both series regardless of its ordinal index in that series.
        XCTAssertEqual(earlyPoints[0].xFraction ?? -1, 0.0, accuracy: 0.000_1)
        XCTAssertEqual(earlyPoints[1].xFraction ?? -1, 0.5, accuracy: 0.000_1)
        XCTAssertEqual(latePoints[0].xFraction ?? -1, 0.5, accuracy: 0.000_1)
        XCTAssertEqual(latePoints[1].xFraction ?? -1, 1.0, accuracy: 0.000_1)
    }

    func testCachedGraphPathMatchesDirectSmoothedCurveAndReusesPath() throws {
        let samples = [12.0, 35.0, 18.0, 42.0, 24.0].enumerated().map { index, latency in
            PingResult.success(
                hostID: UUID(),
                latency: .milliseconds(latency),
                timestamp: Date(timeIntervalSince1970: Double(index))
            )
        }
        let graphData = LatencyGraphData(samples: samples)
        let size = CGSize(width: 160, height: 80)
        let maxValue = graphData.scale.axisMaximumMilliseconds
        let expectedPoints = samples.enumerated().map { index, sample in
            let x = size.width * CGFloat(index) / CGFloat(samples.count - 1)
            let normalized = min(sample.latency!.milliseconds / maxValue, 1)
            return CGPoint(x: x, y: size.height - size.height * CGFloat(normalized))
        }
        let expected = LatencyCurve.smoothedPath(points: expectedPoints, closed: false)

        let first = try XCTUnwrap(graphData.smoothedPathSegments(size: size).first?.path)
        let second = try XCTUnwrap(graphData.smoothedPathSegments(size: size).first?.path)

        XCTAssertEqual(first.elements(), expected.elements())
        XCTAssertTrue(first === second)
    }

    func testSmoothedPathWithNoPointsIsEmpty() {
        let path = LatencyCurve.smoothedPath(points: [], closed: false)

        XCTAssertTrue(path.elements().isEmpty)
    }

    func testSmoothedPathWithOnePointIncludesDrawableZeroLengthLine() {
        let point = CGPoint(x: 12, y: 8)
        let elements = LatencyCurve.smoothedPath(points: [point], closed: false).elements()

        XCTAssertEqual(elements.map(\.kind), [.moveToPoint, .addLineToPoint])
        XCTAssertEqual(elements.map(\.endPoint), [point, point])
    }

    func testSmoothedPathWithTwoPointsStaysStraight() {
        let points = [CGPoint(x: 0, y: 10), CGPoint(x: 40, y: 20)]
        let elements = LatencyCurve.smoothedPath(points: points, closed: false).elements()

        XCTAssertEqual(elements.map(\.kind), [.moveToPoint, .addLineToPoint])
        XCTAssertEqual(elements.map(\.endPoint), points)
    }

    func testSmoothedPathPassesThroughInputSamplePoints() {
        let points = [
            CGPoint(x: 0, y: 40),
            CGPoint(x: 30, y: 12),
            CGPoint(x: 60, y: 34),
            CGPoint(x: 90, y: 18),
            CGPoint(x: 120, y: 30)
        ]
        let elements = LatencyCurve.smoothedPath(points: points, closed: false).elements()

        XCTAssertEqual(elements.first?.endPoint, points.first)
        XCTAssertEqual(elements.dropFirst().map(\.endPoint), Array(points.dropFirst()))
    }

    func testSmoothedPathControlPointsStayMonotonicAndInsidePointBounds() {
        let points = [
            CGPoint(x: 0, y: 48),
            CGPoint(x: 20, y: 8),
            CGPoint(x: 45, y: 42),
            CGPoint(x: 80, y: 12),
            CGPoint(x: 120, y: 36)
        ]
        let elements = LatencyCurve.smoothedPath(points: points, closed: false).elements()
        let controlPoints = elements.flatMap(\.points)
        let minY = points.map(\.y).min()!
        let maxY = points.map(\.y).max()!

        XCTAssertFalse(controlPoints.isEmpty)
        XCTAssertEqual(controlPoints.map(\.x), controlPoints.map(\.x).sorted())
        for point in controlPoints {
            XCTAssertGreaterThanOrEqual(point.y, minY - 0.001)
            XCTAssertLessThanOrEqual(point.y, maxY + 0.001)
        }
    }
}

private struct PathElement: Equatable {
    enum Kind: Equatable {
        case moveToPoint
        case addLineToPoint
        case addQuadCurveToPoint
        case addCurveToPoint
        case closeSubpath
    }

    let kind: Kind
    let points: [CGPoint]

    var endPoint: CGPoint? {
        points.last
    }
}

private extension CGPath {
    func elements() -> [PathElement] {
        var elements: [PathElement] = []
        applyWithBlock { elementPointer in
            let element = elementPointer.pointee
            switch element.type {
            case .moveToPoint:
                elements.append(PathElement(kind: .moveToPoint, points: [element.points[0]]))
            case .addLineToPoint:
                elements.append(PathElement(kind: .addLineToPoint, points: [element.points[0]]))
            case .addQuadCurveToPoint:
                elements.append(PathElement(kind: .addQuadCurveToPoint, points: [element.points[0], element.points[1]]))
            case .addCurveToPoint:
                elements.append(PathElement(kind: .addCurveToPoint, points: [element.points[0], element.points[1], element.points[2]]))
            case .closeSubpath:
                elements.append(PathElement(kind: .closeSubpath, points: []))
            @unknown default:
                break
            }
        }
        return elements
    }
}
