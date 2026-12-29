import XCTest
@testable import PingScopeCore

final class BoundedBufferTests: XCTestCase {
    func testRepeatedWrappedPopsReuseRingSlotsAndPreservePrependDropSemantics() throws {
        var buffer = BoundedBuffer<Int>(capacity: 4)
        for value in 1...6 {
            buffer.append(value)
        }

        XCTAssertEqual(buffer.elements, [3, 4, 5, 6])
        XCTAssertEqual(buffer.droppedCount, 2)
        XCTAssertEqual(buffer.popPrefix(1), [3])
        XCTAssertEqual(buffer.elements, [4, 5, 6])
        XCTAssertEqual(try ringStorageSlotCount(buffer), 4)
        XCTAssertEqual(try ringStartIndex(buffer), 3)

        XCTAssertEqual(buffer.append(7), 0)
        XCTAssertEqual(buffer.popPrefix(2), [4, 5])
        XCTAssertEqual(buffer.append(8), 0)
        XCTAssertEqual(buffer.append(9), 0)
        XCTAssertEqual(buffer.elements, [6, 7, 8, 9])
        XCTAssertEqual(buffer.droppedCount, 2)
        XCTAssertEqual(try ringStorageSlotCount(buffer), 4)
        XCTAssertEqual(try ringStartIndex(buffer), 1)

        XCTAssertEqual(buffer.popPrefix(1), [6])
        buffer.prepend(contentsOf: [5, 6])
        XCTAssertEqual(buffer.elements, [5, 6, 7, 8])
        XCTAssertEqual(buffer.droppedCount, 3)
        XCTAssertEqual(buffer.popPrefix(2), [5, 6])
        XCTAssertEqual(buffer.append(10), 0)
        XCTAssertEqual(buffer.append(11), 0)
        XCTAssertEqual(buffer.elements, [7, 8, 10, 11])
        XCTAssertEqual(try ringStorageSlotCount(buffer), 4)
    }

    func testRuntimeCapacityAboveLegacyLimitIsPreservedAndRoundTrips() throws {
        var buffer = BoundedBuffer<Int>(capacity: 5_000)
        XCTAssertEqual(buffer.capacity, 5_000)
        buffer.append(1)
        let encoded = try JSONEncoder().encode(buffer)
        let decoded = try JSONDecoder().decode(BoundedBuffer<Int>.self, from: encoded)
        XCTAssertEqual(decoded.capacity, 5_000)
        XCTAssertEqual(decoded.elements, [1])

        buffer.setCapacity(6_000)
        XCTAssertEqual(buffer.capacity, 6_000)
    }

    func testDecodingClampsCapacityAndSaturatesDroppedCount() throws {
        let max = BoundedBuffer<Int>.maximumDecodedCapacity
        let tooLarge = try JSONSerialization.data(withJSONObject: [
            "capacity": max + 1,
            "elements": [1],
            "droppedCount": 0,
        ])
        let clamped = try JSONDecoder().decode(BoundedBuffer<Int>.self, from: tooLarge)
        XCTAssertEqual(clamped.capacity, max)
        XCTAssertEqual(clamped.elements, [1])

        let oversizedElements = Array(1...(max + 3))
        let clampedWithOverflow = try JSONSerialization.data(withJSONObject: [
            "capacity": max + 1,
            "elements": oversizedElements,
            "droppedCount": 2,
        ])
        let clampedWithDropped = try JSONDecoder().decode(BoundedBuffer<Int>.self, from: clampedWithOverflow)
        XCTAssertEqual(clampedWithDropped.capacity, max)
        XCTAssertEqual(clampedWithDropped.elements, Array(oversizedElements.suffix(max)))
        XCTAssertEqual(
            clampedWithDropped.droppedCount,
            5,
            "elements truncated by the decoded capacity clamp must add to the persisted dropped count"
        )

        let zero = try JSONSerialization.data(withJSONObject: [
            "capacity": 0,
            "elements": [],
            "droppedCount": 0,
        ])
        XCTAssertEqual(try JSONDecoder().decode(BoundedBuffer<Int>.self, from: zero).capacity, 1)

        let saturated = try JSONSerialization.data(withJSONObject: [
            "capacity": 2,
            "elements": [1, 2],
            "droppedCount": Int.max,
        ])
        var decoded = try JSONDecoder().decode(BoundedBuffer<Int>.self, from: saturated)
        decoded.setCapacity(1)
        XCTAssertEqual(decoded.droppedCount, Int.max, "saturate instead of overflowing when shrinking")
        XCTAssertEqual(decoded.elements, [2])
    }

    private func ringStorageSlotCount<Element>(_ buffer: BoundedBuffer<Element>) throws -> Int {
        let storage = try XCTUnwrap(Mirror(reflecting: buffer).children.first { $0.label == "storage" })
        return Mirror(reflecting: storage.value).children.count
    }

    private func ringStartIndex<Element>(_ buffer: BoundedBuffer<Element>) throws -> Int {
        let startIndex = try XCTUnwrap(Mirror(reflecting: buffer).children.first { $0.label == "startIndex" })
        return try XCTUnwrap(startIndex.value as? Int)
    }
}
