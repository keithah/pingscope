/// Decodes each element independently; one malformed host/sample/health
/// row must not invalidate the whole widget or Live Activity.
package struct LossyArray<Element: Decodable>: Decodable {
    package let elements: [Element]
    let wasEmpty: Bool
    package init(from decoder: any Decoder) throws {
        var container = try decoder.unkeyedContainer()
        wasEmpty = container.isAtEnd
        var elements: [Element] = []
        while !container.isAtEnd {
            if let element = try? container.decode(Element.self) {
                elements.append(element)
            } else {
                // Skip exactly one element to stay in sync. A failed
                // Element decode may leave the index unmoved, so consume
                // the raw JSON value with a flexible decoder.
                guard (try? container.decode(FlexibleValue.self)) != nil else { break }
            }
        }
        self.elements = elements
    }

    /// Consumes any single JSON value (used only to skip a bad element).
    private enum FlexibleValue: Decodable {
        case scalar, array, object
        init(from decoder: any Decoder) throws {
            if let single = try? decoder.singleValueContainer() {
                if single.decodeNil() { self = .scalar; return }
                if (try? single.decode(Bool.self)) != nil { self = .scalar; return }
                if (try? single.decode(Double.self)) != nil { self = .scalar; return }
                if (try? single.decode(String.self)) != nil { self = .scalar; return }
            }
            if var nested = try? decoder.unkeyedContainer() {
                while !nested.isAtEnd, (try? nested.decode(FlexibleValue.self)) != nil {}
                self = .array
                return
            }
            _ = try decoder.container(keyedBy: FlexibleKeys.self)
            self = .object
        }
        private struct FlexibleKeys: CodingKey {
            var stringValue: String
            var intValue: Int?
            init?(stringValue: String) { self.stringValue = stringValue }
            init?(intValue: Int) { stringValue = String(intValue); self.intValue = intValue }
        }
    }
}
