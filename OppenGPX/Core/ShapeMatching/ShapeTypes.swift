import Foundation

/// A point in the drawing plane.
///
/// Drawing input uses canvas coordinates: x to the right, y **down**, nominally
/// 0...1. `NormalizedShape` output uses a map-like plane: x to the east, y to
/// the north (y up).
public struct ShapePoint: Equatable, Hashable, Sendable {
    public var x: Double
    public var y: Double

    public init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }

    @inline(__always)
    public func distance(to other: ShapePoint) -> Double {
        let dx = x - other.x
        let dy = y - other.y
        return (dx * dx + dy * dy).squareRoot()
    }
}

/// Why a drawing or a size request was rejected.
public enum ShapeError: Error, Equatable, Sendable, CustomStringConvertible {
    /// No strokes, or only strokes without points.
    case emptyDrawing
    /// A coordinate is NaN or infinite.
    case invalidPoint
    /// Fewer distinct points (after removing near-duplicates) than required.
    case tooFewPoints(found: Int, required: Int)
    /// The drawing's longest bounding-box side is below the minimum.
    case degenerateSize(size: Double, minimum: Double)
    /// More strokes than the sample budget can represent (2 samples each).
    case tooManyStrokes(count: Int, maximum: Int)
    /// A normalization option is outside its valid range.
    case invalidOptions(String)
    /// Target size outside `ShapeSizing.allowedRangeKm`.
    case targetOutOfRange(Double)

    public var description: String {
        switch self {
        case .emptyDrawing:
            return "The drawing is empty."
        case .invalidPoint:
            return "The drawing contains a non-finite coordinate."
        case let .tooFewPoints(found, required):
            return "The drawing has too few distinct points (\(found); at least \(required) needed)."
        case let .degenerateSize(size, minimum):
            return "The drawing is too small (longest side \(size); at least \(minimum) needed)."
        case let .tooManyStrokes(count, maximum):
            return "The drawing has too many strokes (\(count); at most \(maximum) supported)."
        case let .invalidOptions(message):
            return "Invalid shape options: \(message)"
        case let .targetOutOfRange(value):
            return "Target size \(value) km is outside \(ShapeSizing.allowedRangeKm.lowerBound)-\(ShapeSizing.allowedRangeKm.upperBound) km."
        }
    }
}

/// How the target size is applied to a shape.
public enum SizeMode: String, Equatable, Sendable, CaseIterable {
    /// The shape's total path length equals the target. Connector (jump)
    /// segments between strokes count: the runner travels them.
    case routeLength
    /// The longest side of the shape's bounding box equals the target.
    case boundingBox
}

/// Target size of a shape: a mode and a length in kilometres.
public struct ShapeSizing: Equatable, Sendable {
    public static let allowedRangeKm: ClosedRange<Double> = 1...30
    public static let defaultTargetKm = 5.0
    public static let `default` = ShapeSizing(uncheckedMode: .routeLength, targetKm: defaultTargetKm)

    public let mode: SizeMode
    public let targetKm: Double

    public var targetMeters: Double { targetKm * 1_000.0 }

    /// Throws `ShapeError.targetOutOfRange` unless `targetKm` is finite and in 1...30.
    public init(mode: SizeMode = .routeLength, targetKm: Double = ShapeSizing.defaultTargetKm) throws {
        guard targetKm.isFinite, Self.allowedRangeKm.contains(targetKm) else {
            throw ShapeError.targetOutOfRange(targetKm)
        }
        self.mode = mode
        self.targetKm = targetKm
    }

    private init(uncheckedMode: SizeMode, targetKm: Double) {
        mode = uncheckedMode
        self.targetKm = targetKm
    }
}

/// A drawing reduced to a fixed number of equally spaced sample points.
///
/// - Points are centred on the bounding-box centre; the longest bounding-box
///   side is exactly 1 and the aspect ratio is kept (`width`, `height`).
/// - y points north (the canvas y axis is flipped on input).
/// - Closed shapes end exactly where they start (`points.last == points.first`).
/// - Segment `i` runs from `points[i]` to `points[i + 1]`. Segments listed in
///   `jumpSegments` are connectors between two strokes (the pen was lifted):
///   they are not part of the drawn outline, and the later scoring treats them
///   as connectors. The drawn points are equally spaced along the path (equal
///   arc length within a stroke; strokes get a share of the sample budget in
///   proportion to their length, so spacing is only approximately equal across
///   strokes). Chords at sharp corners are shorter than the arc spacing.
/// - `retraceSegments` (text mode; empty for drawings) are drawn segments that
///   walk over an earlier part of the outline again. They are part of the
///   outline; the turn-round points of such a path are intended (see
///   `turnaroundSamples`). Several consecutive jump segments form one connector
///   with a bend (text mode only).
public struct NormalizedShape: Equatable, Sendable {
    public let points: [ShapePoint]
    public let isClosed: Bool
    /// Segment indices (`0 ..< points.count - 1`) that are stroke connectors.
    public let jumpSegments: [Int]
    /// Number of strokes after dropping dots and merging touching strokes.
    public let strokeCount: Int
    /// Length of the drawn segments in shape units (connectors excluded).
    public let drawnLength: Double
    /// Length of the connector segments in shape units.
    public let connectorLength: Double
    /// Bounding-box extent in shape units; `max(width, height) == 1`.
    public let width: Double
    public let height: Double
    /// Segment indices that walk over an earlier part of the outline again.
    public var retraceSegments: [Int] = []

    /// Samples where the path turns straight back on purpose (the tip of a
    /// retraced run, or of a link walked there and back). The router keeps a
    /// waypoint there and does not count the reversal as a spur or U-turn.
    /// Always empty without `retraceSegments`, so drawings are unaffected.
    public var turnaroundSamples: [Int] {
        guard !retraceSegments.isEmpty else { return [] }
        let repeated = Set(retraceSegments).union(jumpSegments)
        var result: [Int] = []
        for index in 1..<max(points.count - 1, 1) {
            guard repeated.contains(index - 1) || repeated.contains(index) else { continue }
            let a = points[index - 1], b = points[index], c = points[index + 1]
            let ux = b.x - a.x, uy = b.y - a.y, vx = c.x - b.x, vy = c.y - b.y
            let scale = (ux * ux + uy * uy).squareRoot() * (vx * vx + vy * vy).squareRoot()
            if scale > 0, ux * vx + uy * vy < 0, abs(ux * vy - uy * vx) <= 1e-6 * scale { result.append(index) }
        }
        return result
    }

    public var segmentCount: Int { points.count - 1 }
    public var totalLength: Double { drawnLength + connectorLength }
    public var hasJumps: Bool { !jumpSegments.isEmpty }

    public func isJump(segment index: Int) -> Bool {
        jumpSegments.contains(index)   // jumpSegments is short (< sample budget / 2)
    }

    /// Metres per shape unit for a sizing request; `scale` is an extra factor
    /// (for example 0.9 / 1.1 scale variations).
    public func metersPerUnit(for sizing: ShapeSizing, scale: Double = 1.0) -> Double {
        let base: Double
        switch sizing.mode {
        case .routeLength: base = sizing.targetMeters / totalLength
        case .boundingBox: base = sizing.targetMeters / max(width, height)
        }
        return base * scale
    }

    /// Sample points in metres in a local plane (x east, y north) centred on
    /// the shape's bounding-box centre.
    public func scaledPoints(sizing: ShapeSizing, scale: Double = 1.0) -> [ShapePoint] {
        let factor = metersPerUnit(for: sizing, scale: scale)
        return points.map { ShapePoint(x: $0.x * factor, y: $0.y * factor) }
    }

    /// Total path length (drawn + connectors) in metres for a sizing request.
    public func totalLengthMeters(sizing: ShapeSizing, scale: Double = 1.0) -> Double {
        totalLength * metersPerUnit(for: sizing, scale: scale)
    }

    /// Drawn path length (connectors excluded) in metres for a sizing request.
    public func drawnLengthMeters(sizing: ShapeSizing, scale: Double = 1.0) -> Double {
        drawnLength * metersPerUnit(for: sizing, scale: scale)
    }

    /// Signed area (shoelace) in shape units²; positive for counter-clockwise
    /// outlines in the y-up plane. Meaningful for closed shapes.
    public var signedArea: Double {
        var sum = 0.0
        for index in 0..<(points.count - 1) {
            sum += points[index].x * points[index + 1].y - points[index + 1].x * points[index].y
        }
        return sum / 2.0
    }
}
