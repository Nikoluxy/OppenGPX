import Foundation

/// Built-in parametric outlines. All are closed and run clockwise on screen,
/// starting at the top (square: top-left corner; heart: top cleft). Strokes are returned in
/// canvas coordinates (y down) inside the 0...1 box and go through the same
/// `ShapeNormalizer` as hand-drawn input (without simplification/smoothing).
public enum ShapeTemplate: String, CaseIterable, Sendable {
    case heart
    case circle
    case square
    case triangle
    case star

    /// One closed stroke (`last == first`) in canvas coordinates.
    public var strokes: [[ShapePoint]] {
        switch self {
        case .circle:
            return [Self.circleOutline()]
        case .square:
            return [Self.polygon([(0.1, 0.1), (0.9, 0.1), (0.9, 0.9), (0.1, 0.9)])]
        case .triangle:
            // Equilateral, apex up: side 0.8, height 0.8·√3/2.
            let height = 0.8 * 3.0.squareRoot() / 2
            let top = (1 - height) / 2
            return [Self.polygon([(0.5, top), (0.9, top + height), (0.1, top + height)])]
        case .star:
            return [Self.starOutline()]
        case .heart:
            return [Self.heartOutline()]
        }
    }

    /// The template as a `NormalizedShape` (default 96 samples).
    public func normalizedShape(sampleCount: Int = 96) throws -> NormalizedShape {
        var options = ShapeNormalizationOptions.template
        options.sampleCount = sampleCount
        return try ShapeNormalizer.normalize(strokes: strokes, options: options)
    }

    // MARK: - Outlines

    private static func polygon(_ corners: [(Double, Double)]) -> [ShapePoint] {
        let points = corners.map { ShapePoint(x: $0.0, y: $0.1) }
        return points + [points[0]]
    }

    private static func circleOutline() -> [ShapePoint] {
        let steps = 360
        return (0...steps).map { index in
            let angle = 2 * Double.pi * Double(index) / Double(steps)
            return ShapePoint(x: 0.5 + 0.4 * sin(angle), y: 0.5 - 0.4 * cos(angle))
        }
    }

    /// Five-pointed star: 10 vertices alternating outer radius 0.45 and inner 0.18.
    private static func starOutline() -> [ShapePoint] {
        var points: [ShapePoint] = []
        for index in 0..<10 {
            let radius = index % 2 == 0 ? 0.45 : 0.18
            let angle = Double.pi * Double(index) / 5
            points.append(ShapePoint(x: 0.5 + radius * sin(angle), y: 0.55 - radius * cos(angle)))
        }
        return points + [points[0]]
    }

    /// Classic parametric heart: x = 16 sin³t, y = 13 cos t − 5 cos 2t − 2 cos 3t − cos 4t.
    private static func heartOutline() -> [ShapePoint] {
        let steps = 360
        let raw: [(Double, Double)] = (0...steps).map { index in
            let t = 2 * Double.pi * Double(index) / Double(steps)
            let x = 16 * pow(sin(t), 3)
            let y = 13 * cos(t) - 5 * cos(2 * t) - 2 * cos(3 * t) - cos(4 * t)
            return (x, y)
        }
        let minX = raw.map(\.0).min()!, maxX = raw.map(\.0).max()!
        let minY = raw.map(\.1).min()!, maxY = raw.map(\.1).max()!
        let side = max(maxX - minX, maxY - minY)
        // Fit into 0.1...0.9 and flip y (canvas y runs down).
        let scale = 0.8 / side
        var points = raw.map { ShapePoint(x: 0.5 + ($0.0 - (minX + maxX) / 2) * scale,
                                          y: 0.5 - ($0.1 - (minY + maxY) / 2) * scale) }
        points[points.count - 1] = points[0]       // exact closure despite float error
        return points
    }
}
