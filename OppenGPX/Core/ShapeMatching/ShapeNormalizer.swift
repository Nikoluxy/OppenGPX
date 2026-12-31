import Foundation

/// Tunable parameters of the drawing normalization. Lengths marked "ratio"
/// are relative to the drawing's longest bounding-box side, so the pipeline
/// behaves the same for small and large drawings.
public struct ShapeNormalizationOptions: Equatable, Sendable {
    public static let sampleCountRange: ClosedRange<Int> = 8...1_024

    /// Number of equally spaced output points (default 96).
    public var sampleCount = 96
    /// Minimum distinct points (after duplicate removal) over the whole drawing.
    public var minimumInputPoints = 3
    /// Minimum longest bounding-box side in input units (canvas fraction).
    public var minimumShapeSize = 0.02
    /// Consecutive points closer than this ratio are merged.
    public var duplicateToleranceRatio = 0.005
    /// Ramer–Douglas–Peucker tolerance; 0 disables simplification.
    public var simplifyToleranceRatio = 0.01
    /// Number of light smoothing passes (0 disables). Smoothing runs on a dense
    /// intermediate resampling (`smoothingDensity` × `sampleCount` points), so
    /// it rounds corners only by about one output sample spacing.
    public var smoothingPasses = 2
    /// Weight of the neighbour midpoint per pass: p' = p + factor × (mid − p).
    public var smoothingFactor = 0.5
    public var smoothingDensity = 4
    /// The drawing is closed when its start–end gap is at most this ratio.
    public var closureGapRatio = 0.10

    public init() {}

    /// Hand-drawn input: duplicate removal, simplification, light smoothing.
    public static let drawing = ShapeNormalizationOptions()

    /// Exact outlines (templates): no simplification or smoothing.
    public static var template: ShapeNormalizationOptions {
        var options = ShapeNormalizationOptions()
        options.duplicateToleranceRatio = 1e-9
        options.simplifyToleranceRatio = 0
        options.smoothingPasses = 0
        return options
    }

    func validate() throws {
        guard Self.sampleCountRange.contains(sampleCount) else {
            throw ShapeError.invalidOptions("sampleCount must be in \(Self.sampleCountRange)")
        }
        guard minimumInputPoints >= 2 else { throw ShapeError.invalidOptions("minimumInputPoints must be >= 2") }
        guard minimumShapeSize.isFinite, minimumShapeSize >= 0 else {
            throw ShapeError.invalidOptions("minimumShapeSize must be >= 0")
        }
        guard duplicateToleranceRatio.isFinite, (0..<0.5).contains(duplicateToleranceRatio) else {
            throw ShapeError.invalidOptions("duplicateToleranceRatio must be in 0..<0.5")
        }
        guard simplifyToleranceRatio.isFinite, (0..<0.5).contains(simplifyToleranceRatio) else {
            throw ShapeError.invalidOptions("simplifyToleranceRatio must be in 0..<0.5")
        }
        guard smoothingPasses >= 0, smoothingPasses <= 16 else {
            throw ShapeError.invalidOptions("smoothingPasses must be in 0...16")
        }
        guard smoothingFactor.isFinite, (0...1).contains(smoothingFactor), smoothingDensity >= 1 else {
            throw ShapeError.invalidOptions("smoothingFactor must be in 0...1 and smoothingDensity >= 1")
        }
        guard closureGapRatio.isFinite, (0..<1).contains(closureGapRatio) else {
            throw ShapeError.invalidOptions("closureGapRatio must be in 0..<1")
        }
    }
}

/// Turns raw strokes into a `NormalizedShape`.
///
/// Steps (each one is a separate function so it can be tested alone):
/// 1. validate input, reject empty / degenerate drawings;
/// 2. `removeDuplicates` per stroke, drop dots, merge strokes that touch;
/// 3. `simplify` (Ramer–Douglas–Peucker) per stroke;
/// 4. closure detection on the overall start and end, closing the last stroke;
/// 5. `smooth` (light 3-point averaging on a dense intermediate resampling);
/// 6. `resampleStrokes`: equal spacing, a share of the sample budget per
///    stroke, one connector segment between consecutive strokes;
/// 7. centre, flip y, scale the longest side to 1.
public enum ShapeNormalizer {

    /// One or more strokes in canvas coordinates (y down, nominally 0...1),
    /// joined in drawing order.
    public static func normalize(
        strokes: [[ShapePoint]],
        options: ShapeNormalizationOptions = .drawing
    ) throws -> NormalizedShape {
        try options.validate()

        var rawPointCount = 0
        for stroke in strokes {
            for point in stroke {
                guard point.x.isFinite, point.y.isFinite else { throw ShapeError.invalidPoint }
                rawPointCount += 1
            }
        }
        guard rawPointCount > 0 else { throw ShapeError.emptyDrawing }

        let rawSize = longestSide(of: strokes.flatMap { $0 })
        guard rawSize >= options.minimumShapeSize, rawSize > 0 else {
            throw ShapeError.degenerateSize(size: rawSize, minimum: options.minimumShapeSize)
        }
        let duplicateTolerance = options.duplicateToleranceRatio * rawSize

        let deduplicated = strokes.map { removeDuplicates($0, tolerance: duplicateTolerance) }
        let distinctCount = deduplicated.reduce(0) { $0 + $1.count }
        let usable = deduplicated.filter { $0.count >= 2 }       // single points are taps, not strokes
        guard distinctCount >= options.minimumInputPoints, !usable.isEmpty else {
            throw ShapeError.tooFewPoints(found: distinctCount, required: options.minimumInputPoints)
        }

        var joined = mergeTouchingStrokes(usable, tolerance: duplicateTolerance)
        let maximumStrokes = options.sampleCount / 2
        guard joined.count <= maximumStrokes else {
            throw ShapeError.tooManyStrokes(count: joined.count, maximum: maximumStrokes)
        }

        if options.simplifyToleranceRatio > 0 {
            let tolerance = options.simplifyToleranceRatio * rawSize
            joined = joined.map { simplify($0, tolerance: tolerance) }
        }

        // Closure: overall start vs overall end.
        let start = joined[0][0]
        let end = joined[joined.count - 1][joined[joined.count - 1].count - 1]
        let gap = start.distance(to: end)
        let isClosed = gap <= options.closureGapRatio * rawSize
        if isClosed {
            let last = joined.count - 1
            if gap <= duplicateTolerance {
                joined[last][joined[last].count - 1] = start
            } else {
                joined[last].append(start)
            }
        }

        if options.smoothingPasses > 0 {
            let dense = resampleStrokes(joined, totalPoints: options.smoothingDensity * options.sampleCount)
            let cyclic = isClosed && dense.strokes.count == 1
            joined = dense.strokes.map {
                smooth($0, passes: options.smoothingPasses, factor: options.smoothingFactor, cyclic: cyclic)
            }
        }

        let resampled = resampleStrokes(joined, totalPoints: options.sampleCount)
        return makeShape(canvasStrokes: resampled.strokes, isClosed: isClosed)
    }

    // MARK: - Steps

    /// Removes consecutive points closer than `tolerance`. The first point is
    /// kept; the last point of the input always survives (it replaces a kept
    /// point that lies within `tolerance` of it).
    static func removeDuplicates(_ points: [ShapePoint], tolerance: Double) -> [ShapePoint] {
        guard var last = points.first else { return [] }
        var kept = [last]
        for point in points.dropFirst() {
            if point.distance(to: last) > tolerance {
                kept.append(point)
                last = point
            }
        }
        if let final = points.last, kept.count > 1, kept[kept.count - 1] != final,
           final.distance(to: kept[kept.count - 1]) <= tolerance {
            kept[kept.count - 1] = final
        }
        return kept
    }

    /// Joins consecutive strokes whose end and next start lie within `tolerance`
    /// (the pen did not really leave the path).
    static func mergeTouchingStrokes(_ strokes: [[ShapePoint]], tolerance: Double) -> [[ShapePoint]] {
        var result: [[ShapePoint]] = []
        for stroke in strokes {
            if let previous = result.last, let end = previous.last, let first = stroke.first,
               end.distance(to: first) <= tolerance {
                result[result.count - 1] = previous + stroke.dropFirst()
            } else {
                result.append(stroke)
            }
        }
        return result
    }

    /// Ramer–Douglas–Peucker (iterative). Endpoints are always kept. When the
    /// first and last point coincide (a loop) the distance to that single point
    /// is used.
    static func simplify(_ points: [ShapePoint], tolerance: Double) -> [ShapePoint] {
        guard points.count > 2, tolerance > 0 else { return points }
        var keep = [Bool](repeating: false, count: points.count)
        keep[0] = true
        keep[points.count - 1] = true
        var stack: [(Int, Int)] = [(0, points.count - 1)]
        while let (first, last) = stack.popLast() {
            guard last - first > 1 else { continue }
            var farthest = -1
            var farthestDistance = tolerance
            for index in (first + 1)..<last {
                let distance = distanceToSegment(points[index], points[first], points[last])
                if distance > farthestDistance {
                    farthestDistance = distance
                    farthest = index
                }
            }
            if farthest >= 0 {
                keep[farthest] = true
                stack.append((first, farthest))
                stack.append((farthest, last))
            }
        }
        return zip(points, keep).compactMap { $1 ? $0 : nil }
    }

    /// Light smoothing: `passes` times p' = p + factor × (mid(prev, next) − p).
    /// Open polylines keep both endpoints. With `cyclic`, the polyline is a loop
    /// (`first == last`): the seam is smoothed too and the loop stays closed.
    static func smooth(_ points: [ShapePoint], passes: Int, factor: Double, cyclic: Bool) -> [ShapePoint] {
        guard passes > 0, points.count >= 3 else { return points }
        var current = points
        for _ in 0..<passes {
            var next = current
            let count = current.count
            for index in 1..<(count - 1) {
                next[index] = relax(current[index], current[index - 1], current[index + 1], factor)
            }
            if cyclic {
                // Distinct points are 0 ..< count - 1; the seam neighbours are 1 and count - 2.
                let seam = relax(current[0], current[count - 2], current[1], factor)
                next[0] = seam
                next[count - 1] = seam
            }
            current = next
        }
        return current
    }

    /// `count` points at equal arc-length spacing along a polyline, including
    /// both end points.
    static func resample(_ points: [ShapePoint], count: Int) -> [ShapePoint] {
        precondition(points.count >= 2 && count >= 2, "resample needs a polyline and at least two samples")
        var cumulative = [Double](repeating: 0, count: points.count)
        for index in 1..<points.count {
            cumulative[index] = cumulative[index - 1] + points[index].distance(to: points[index - 1])
        }
        let total = cumulative[points.count - 1]
        guard total > 0 else { return [ShapePoint](repeating: points[0], count: count) }

        var result = [points[0]]
        result.reserveCapacity(count)
        var segment = 0
        for sample in 1..<(count - 1) {
            let target = total * Double(sample) / Double(count - 1)
            while segment < points.count - 2 && cumulative[segment + 1] < target { segment += 1 }
            let length = cumulative[segment + 1] - cumulative[segment]
            let t = length > 0 ? (target - cumulative[segment]) / length : 0
            let a = points[segment], b = points[segment + 1]
            result.append(ShapePoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t))
        }
        result.append(points[points.count - 1])
        return result
    }

    /// Splits `totalPoints` over the strokes (every stroke gets at least one
    /// segment, the rest in proportion to its length, largest remainder) and
    /// resamples each stroke at equal spacing. Returns the strokes and the
    /// number of segments per stroke.
    static func resampleStrokes(_ strokes: [[ShapePoint]], totalPoints: Int) -> (strokes: [[ShapePoint]], segments: [Int]) {
        let lengths = strokes.map(pathLength)
        let segments = allocateSegments(lengths: lengths, total: totalPoints - strokes.count)
        let resampled = zip(strokes, segments).map { resample($0, count: $1 + 1) }
        return (resampled, segments)
    }

    /// Distributes `total` segments: each entry ≥ 1, sum == `total`, shares
    /// proportional to `lengths` (largest remainder; ties go to the lower index).
    static func allocateSegments(lengths: [Double], total: Int) -> [Int] {
        precondition(total >= lengths.count && !lengths.isEmpty, "not enough segments for the strokes")
        let sum = lengths.reduce(0, +)
        let ideal = lengths.map { sum > 0 ? $0 / sum * Double(total) : Double(total) / Double(lengths.count) }
        var counts = ideal.map { max(1, Int($0.rounded(.down))) }
        var assigned = counts.reduce(0, +)
        while assigned < total {
            var best = 0
            var bestDeficit = -Double.infinity
            for (index, value) in ideal.enumerated() where value - Double(counts[index]) > bestDeficit {
                bestDeficit = value - Double(counts[index])
                best = index
            }
            counts[best] += 1
            assigned += 1
        }
        while assigned > total {
            var best = -1
            var bestSurplus = -Double.infinity
            for (index, value) in ideal.enumerated() where counts[index] > 1 && Double(counts[index]) - value > bestSurplus {
                bestSurplus = Double(counts[index]) - value
                best = index
            }
            counts[best] -= 1
            assigned -= 1
        }
        return counts
    }

    // MARK: - Helpers

    static func pathLength(_ points: [ShapePoint]) -> Double {
        var length = 0.0
        for index in 1..<max(points.count, 1) { length += points[index].distance(to: points[index - 1]) }
        return length
    }

    static func longestSide(of points: [ShapePoint]) -> Double {
        guard let first = points.first else { return 0 }
        var minX = first.x, maxX = first.x, minY = first.y, maxY = first.y
        for point in points {
            minX = min(minX, point.x); maxX = max(maxX, point.x)
            minY = min(minY, point.y); maxY = max(maxY, point.y)
        }
        return max(maxX - minX, maxY - minY)
    }

    static func distanceToSegment(_ p: ShapePoint, _ a: ShapePoint, _ b: ShapePoint) -> Double {
        let dx = b.x - a.x, dy = b.y - a.y
        let lengthSquared = dx * dx + dy * dy
        guard lengthSquared > 0 else { return p.distance(to: a) }
        let t = min(max(((p.x - a.x) * dx + (p.y - a.y) * dy) / lengthSquared, 0), 1)
        return p.distance(to: ShapePoint(x: a.x + t * dx, y: a.y + t * dy))
    }

    private static func relax(_ p: ShapePoint, _ previous: ShapePoint, _ next: ShapePoint, _ factor: Double) -> ShapePoint {
        ShapePoint(x: p.x + factor * ((previous.x + next.x) / 2 - p.x),
                   y: p.y + factor * ((previous.y + next.y) / 2 - p.y))
    }

    /// Joins the resampled strokes, centres them, flips y and scales the
    /// longest bounding-box side to 1.
    private static func makeShape(canvasStrokes: [[ShapePoint]], isClosed: Bool) -> NormalizedShape {
        var points: [ShapePoint] = []
        var jumps: [Int] = []
        for (index, stroke) in canvasStrokes.enumerated() {
            if index > 0 { jumps.append(points.count - 1) }     // connector: previous end -> this start
            points += stroke
        }
        let all = points
        let minX = all.map(\.x).min()!, maxX = all.map(\.x).max()!
        let minY = all.map(\.y).min()!, maxY = all.map(\.y).max()!
        let side = max(maxX - minX, maxY - minY)
        let centerX = (minX + maxX) / 2, centerY = (minY + maxY) / 2
        let normalized = all.map { ShapePoint(x: ($0.x - centerX) / side, y: -($0.y - centerY) / side) }

        var drawn = 0.0
        var connectors = 0.0
        let jumpSet = Set(jumps)
        for index in 0..<(normalized.count - 1) {
            let length = normalized[index].distance(to: normalized[index + 1])
            if jumpSet.contains(index) { connectors += length } else { drawn += length }
        }
        return NormalizedShape(points: normalized, isClosed: isClosed, jumpSegments: jumps,
                               strokeCount: canvasStrokes.count, drawnLength: drawn, connectorLength: connectors,
                               width: (maxX - minX) / side, height: (maxY - minY) / side)
    }
}
