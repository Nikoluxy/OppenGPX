import Foundation

/// How the size of a text is chosen.
public enum TextSizing: Equatable, Sendable {
    /// Total route length (connectors and retraces included); the default.
    case routeLength(km: Double)
    /// Cap height of the letters on the ground.
    case letterHeight(meters: Double)
}

/// A resolved size: what the matcher gets and what it means on the ground.
public struct TextSize: Equatable, Sendable {
    /// Route-length sizing for `ShapeMatcher.match`.
    public let sizing: ShapeSizing
    public let letterHeightMeters: Double
    /// Width of the word on the ground (before the matcher's scale variation).
    public let widthMeters: Double

    public var totalKm: Double { sizing.targetKm }
}

/// How long the matched route of a text is expected to be. Routes come out longer than requested (they follow
/// roads around corners and to turn-round points); the factor is the median of displayed / requested length over
/// the best routes of test searches with the text settings (`ShapeMatchConfig.forText` and legibility ranking;
/// ten words, Istanbul, Ankara and Kırklareli, letters of 500 m).
/// An estimate only: the real length is shown after matching.
public enum TextRouteEstimate {
    public static func factor(for profile: RoutingProfile.Kind) -> Double {
        switch profile {
        case .foot: return 1.29
        case .bicycle: return 1.36
        }
    }

    public static func routedKm(requestedKm: Double, profile: RoutingProfile.Kind) -> Double {
        requestedKm * factor(for: profile)
    }
}

/// A text turned into the matcher's input.
public struct TextShape: Equatable, Sendable {
    /// Smallest letter height offered. One grid unit is then 67 m, about one
    /// street block (median road edge 24-60 m, 90th percentile
    /// 81-138 m in dense town centres of Istanbul, Ankara and Kırklareli), so the
    /// one-unit features (dots, breve, cedilla) can still follow streets.
    public static let minimumLetterHeightMeters = 400.0
    /// Distance between the shape's samples, in grid units.
    public static let sampleSpacing = 1.0

    public let path: TextPath
    /// The same input type as a drawing: connectors are `jumpSegments`, walked-again
    /// strokes are `retraceSegments`.
    public let shape: NormalizedShape
    /// For every shape segment: the letter it belongs to (index into
    /// `path.glyphs`), `nil` for connectors between letters.
    public let segmentGlyphs: [Int?]
    /// Longest side of the path's bounding box in grid units (= 1 shape unit).
    private let gridPerUnit: Double

    public init(_ text: String,
                maximumLength: Int = TextInput.defaultMaximumLength,
                connectorWeight: Double = TextPathBuilder.defaultConnectorWeight) throws {
        self.init(path: try TextPathBuilder.path(for: text, maximumLength: maximumLength, connectorWeight: connectorWeight))
    }

    init(path: TextPath) {
        self.path = path
        var grid = [path.start]
        var jumps: [Int] = []
        var retraces: [Int] = []
        var owners: [Int?] = []
        for segment in path.segments {
            // A connector stays one segment (the matcher routes it as one leg).
            let pieces = segment.kind == .connector ? 1 : max(1, Int((segment.length / Self.sampleSpacing - 1e-9).rounded(.up)))
            for piece in 1...pieces {
                if segment.kind == .connector { jumps.append(grid.count - 1) }
                if segment.kind == .retrace { retraces.append(grid.count - 1) }
                owners.append(segment.glyphIndex)
                let t = Double(piece) / Double(pieces)
                grid.append(piece == pieces ? segment.to
                    : FontPoint(segment.from.x + (segment.to.x - segment.from.x) * t,
                                segment.from.y + (segment.to.y - segment.from.y) * t))
            }
        }
        let xs = grid.map(\.x), ys = grid.map(\.y)
        let minX = xs.min()!, maxX = xs.max()!, minY = ys.min()!, maxY = ys.max()!
        let side = max(maxX - minX, maxY - minY)
        let centerX = (minX + maxX) / 2, centerY = (minY + maxY) / 2
        let points = grid.map { ShapePoint(x: ($0.x - centerX) / side, y: ($0.y - centerY) / side) }

        var drawn = 0.0, connectors = 0.0
        let jumpSet = Set(jumps)
        var strokeCount = 0
        for index in 0..<(points.count - 1) {
            let length = points[index].distance(to: points[index + 1])
            if jumpSet.contains(index) {
                connectors += length
            } else {
                drawn += length
                if index == 0 || jumpSet.contains(index - 1) { strokeCount += 1 }
            }
        }
        shape = NormalizedShape(points: points, isClosed: jumps.isEmpty && grid.first == grid.last, jumpSegments: jumps,
                                strokeCount: strokeCount, drawnLength: drawn, connectorLength: connectors,
                                width: (maxX - minX) / side, height: (maxY - minY) / side, retraceSegments: retraces)
        segmentGlyphs = owners
        gridPerUnit = side
    }

    // MARK: - Size model

    /// Letter height for a total route length.
    public func letterHeightMeters(totalKm: Double) -> Double {
        totalKm * 1_000 * StrokeFont.capHeight / path.totalLength
    }

    /// Total route length for a letter height.
    public func totalKm(letterHeightMeters: Double) -> Double {
        letterHeightMeters * path.totalLength / StrokeFont.capHeight / 1_000
    }

    /// Shortest route that keeps the letters legible (never below the global minimum length).
    public var minimumRouteKm: Double {
        max(totalKm(letterHeightMeters: Self.minimumLetterHeightMeters), ShapeSizing.allowedRangeKm.lowerBound)
    }

    /// Whether any allowed route length keeps the letters legible.
    public var fitsLengthLimit: Bool { minimumRouteKm <= ShapeSizing.allowedRangeKm.upperBound }

    /// Applies the 1-30 km limit and the minimum letter height.
    public func size(_ request: TextSizing) throws -> TextSize {
        let range = ShapeSizing.allowedRangeKm
        guard fitsLengthLimit else {
            throw TextShapeError.textDoesNotFit(minimumRouteKm: minimumRouteKm, maximumKm: range.upperBound)
        }
        let km: Double
        switch request {
        case let .routeLength(requested): km = requested
        case let .letterHeight(meters): km = totalKm(letterHeightMeters: meters)
        }
        guard km.isFinite, km > 0 else { throw TextShapeError.totalOutOfRange(totalKm: km) }
        let height = letterHeightMeters(totalKm: km)
        // The tolerance accepts exactly the minimum length or height despite rounding.
        guard height >= Self.minimumLetterHeightMeters - 1e-6 else {
            throw TextShapeError.letterHeightTooSmall(meters: height, minimum: Self.minimumLetterHeightMeters,
                                                      minimumRouteKm: minimumRouteKm)
        }
        guard range.contains(km) else { throw TextShapeError.totalOutOfRange(totalKm: km) }
        let sizing = try ShapeSizing(mode: .routeLength, targetKm: km)
        return TextSize(sizing: sizing, letterHeightMeters: height,
                        widthMeters: shape.width * shape.metersPerUnit(for: sizing))
    }
}
