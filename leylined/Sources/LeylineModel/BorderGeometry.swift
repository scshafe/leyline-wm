import Foundation

/// @canonical border_geometry -- layout owns two independent distances in
/// points. A ring consumes available space without changing the layout.
public struct BorderGeometry: Equatable, Sendable {
    public enum Field: String, CaseIterable, Sendable {
        case thickness = "border_thickness"
        case gap = "window_gap"
        case margin = "screen_edge_gap"
        public var range: ClosedRange<Int> { self == .thickness ? 0...12 : 0...64 }
    }
    public static let defaults = BorderGeometry()
    public let thickness: Int
    public let gap: Int
    public let margin: Int

    private init() { thickness = 1; gap = 1; margin = 1 }

    public init?(store: JSONValue?) {
        func read(_ field: Field) -> Int? {
            guard let value = store?.objectValue?[field.rawValue] else { return 1 }
            guard let number = value.intValue, let points = Int(exactly: number), field.range.contains(points) else { return nil }
            return points
        }
        guard let width = read(.thickness), let inner = read(.gap), let outer = read(.margin) else { return nil }
        thickness = width; gap = inner; margin = outer
    }

    public var fields: JSONObject {
        [Field.thickness.rawValue: .int(Int64(thickness)), Field.gap.rawValue: .int(Int64(gap)),
         Field.margin.rawValue: .int(Int64(margin))]
    }

    /// Keep this independent of thickness so cosmetic edits never move windows.
    public var spacing: JSONValue {
        .object(["gap": .int(Int64(gap)), "outer_gap": .int(Int64(margin))])
    }

    /// Place excess stroke inside the frame. A screen edge and a shared
    /// edge of the same window can have different amounts of space.
    public func envelope(for frame: Frame, on screen: Frame?) -> Frame {
        func outset(_ distance: Double?) -> Double {
            let room = distance.map { $0 <= Double(margin) + 0.5 ? max(0, $0) : Double(gap) } ?? Double(gap)
            return min(Double(thickness), room)
        }
        let left = outset(screen.map { frame.x - $0.x })
        let right = outset(screen.map { $0.maxX - frame.maxX })
        let top = outset(screen.map { frame.y - $0.y })
        let bottom = outset(screen.map { $0.maxY - frame.maxY })
        return Frame(x: frame.x - left, y: frame.y - top, w: frame.w + left + right, h: frame.h + top + bottom)
    }
}
