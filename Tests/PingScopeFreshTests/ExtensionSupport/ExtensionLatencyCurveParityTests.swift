import CoreGraphics
import PingScopeCore
import PingScopeExtensionSupport
import XCTest

final class ExtensionLatencyCurveParityTests: XCTestCase {
    func testSupportCurveMatchesCoreControlGeometryForRepresentativeAndDegenerateInputs() {
        for points in [
            [] as [CGPoint],
            [CGPoint(x: 1, y: 2)],
            [CGPoint(x: 0, y: 4), CGPoint(x: 8, y: 1)],
            [CGPoint(x: 0, y: 8), CGPoint(x: 4, y: 1), CGPoint(x: 9, y: 7), CGPoint(x: 13, y: 2)],
            // Duplicate points and huge coordinates (drift-prone inputs).
            [CGPoint(x: 0, y: 5), CGPoint(x: 0, y: 5), CGPoint(x: 3, y: 5)],
            [CGPoint(x: 0, y: 0), CGPoint(x: 1_000_000, y: 999_999), CGPoint(x: 2_000_000, y: 0)],
            [CGPoint(x: 5, y: 5), CGPoint(x: 5, y: 5), CGPoint(x: 5, y: 5), CGPoint(x: 6, y: 5)],
        ] {
            XCTAssertEqual(elements(of: LatencyCurve.smoothedPath(points: points, closed: false)), elements(of: ExtensionLatencyCurve.smoothedPath(points: points, closed: false)))
            XCTAssertEqual(elements(of: LatencyCurve.smoothedPath(points: points, closed: true)), elements(of: ExtensionLatencyCurve.smoothedPath(points: points, closed: true)))
        }
    }

    private func elements(of path: CGPath) -> [String] {
        var result: [String] = []
        path.applyWithBlock { pointer in
            let element = pointer.pointee
            let pointCount: Int
            switch element.type {
            case .addCurveToPoint: pointCount = 3
            case .addQuadCurveToPoint: pointCount = 2
            case .moveToPoint, .addLineToPoint: pointCount = 1
            case .closeSubpath: pointCount = 0
            default: pointCount = 0
            }
            let points = (0..<pointCount).map { index in
                let point = element.points[index]
                return "\(point.x),\(point.y)"
            }.joined(separator: ";")
            result.append("\(element.type.rawValue):\(points)")
        }
        return result
    }
}
