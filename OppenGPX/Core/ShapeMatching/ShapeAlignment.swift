import Foundation

/// Parameters of the routing-free alignment score.
///
/// The score is an oriented chamfer distance: for every sample point the
/// distance to the nearest usable *road* (edge polyline) of a component, plus an
/// orientation penalty `orientationWeight × snap radius × |sin Δθ|` where Δθ is
/// the angle between the shape's direction at the sample and the road's. Plain
/// node distance (nodes sit only at intersections) and even plain road distance
/// cannot tell a shape-following place from any other place in a dense street
/// grid (see `docs/SHAPE-MATCHING.md` §4).
public struct AlignmentConfig: Sendable, Equatable {
    /// Snap radius: `fraction × shape size`, clamped to `minimumSnapMeters ... maximumSnapMeters`.
    public var snapFraction = 0.08
    public var minimumSnapMeters = 120.0
    public var maximumSnapMeters = 600.0
    /// Every n-th sample point is snapped (the last one always).
    public var sampleStride = 2
    /// A candidate is rejected when more than this share of the checked samples
    /// has no usable node within the snap radius.
    public var maximumMissFraction = 0.2
    /// Orientation penalty at a perpendicular road, as a share of the snap radius.
    public var orientationWeight = 0.25
    /// Candidates kept for routing (30–50 keeps a search within seconds while leaving enough alternatives).
    public var finalistCount = 40
    /// Finalists must be at least `fraction × shape size` apart (same component).
    public var separationFraction = 0.35
    /// Components considered for a candidate: at most `maximumComponents` with at
    /// least `minimumComponentNodes` nodes (the largest one always qualifies).
    public var minimumComponentNodes = 200
    public var maximumComponents = 4
    /// Local refinement: the best `refineCandidateCount` lattice candidates (at
    /// least `refineSeparationFraction × shape size` apart) are shifted by
    /// `±step` in the 8 compass directions while the alignment improves; the
    /// step starts at `refineInitialMeters` and halves down to
    /// `refineMinimumMeters`. The lattice is 1–3 km, but a shape only "locks on"
    /// to the roads within about its snap radius, so refinement is what finds
    /// the exact place. `refineInitialMeters = 0` disables it.
    public var refineCandidateCount = 150
    public var refineSeparationFraction = 0.35
    public var refineInitialMeters = 500.0
    public var refineMinimumMeters = 30.0
    public var refineMaxMovesPerLevel = 4

    public init() {}

    func snapRadius(shapeSizeMeters: Double) -> Double {
        min(max(snapFraction * shapeSizeMeters, minimumSnapMeters), maximumSnapMeters)
    }
}

struct AlignedCandidate: Sendable, Equatable {
    let candidate: PlacementCandidate
    /// Strong (bicycle) / weak (foot) component all samples snapped into.
    let componentID: Int32
    /// Mean oriented chamfer cost in metres (misses count as the snap radius
    /// plus the largest orientation penalty).
    let meanDistanceMeters: Double
    let misses: Int
}

enum ShapeAligner {
    /// Components worth placing a shape in: the largest ones with enough nodes.
    static func significantComponents(_ strong: StrongComponents, config: AlignmentConfig) -> [Int32] {
        guard strong.count > 0 else { return [] }
        var ids: [Int32] = []
        for id in 0..<strong.count where strong.sizes[id] >= config.minimumComponentNodes {
            ids.append(Int32(id))
            if ids.count == config.maximumComponents { break }
        }
        return ids.isEmpty ? [0] : ids
    }

    /// Best alignment of one candidate over `components`, or `nil` when no
    /// component fits within the snap radius.
    /// Unit tangent of the shape at every sample: central difference over ±2
    /// samples, one-sided at the ends of a stroke (never across a connector).
    /// `nil` only for a degenerate (zero-length) neighbourhood.
    static func tangents(of shapeMeters: [ShapePoint], jumpSegments: [Int]) -> [ShapePoint?] {
        let count = shapeMeters.count
        var lower = [Int](repeating: 0, count: count), upper = [Int](repeating: count - 1, count: count)
        var start = 0
        for jump in jumpSegments + [count - 1] {
            let end = jump == count - 1 ? count - 1 : jump
            for index in start...end { lower[index] = start; upper[index] = end }
            start = end + 1
            if start >= count { break }
        }
        return (0..<count).map { index in
            let a = shapeMeters[max(lower[index], index - 2)], b = shapeMeters[min(upper[index], index + 2)]
            let length = a.distance(to: b)
            return length > 0 ? ShapePoint(x: (b.x - a.x) / length, y: (b.y - a.y) / length) : nil
        }
    }

    static func align(
        _ candidate: PlacementCandidate,
        shapeMeters: [ShapePoint],
        tangents: [ShapePoint?],
        graph: RoutingGraph,
        strong: StrongComponents,
        components: [Int32],
        snapRadius: Double,
        config: AlignmentConfig
    ) -> AlignedCandidate? {
        let plane = LocalPlane(origin: candidate.center)
        var indices = Array(stride(from: 0, to: shapeMeters.count, by: max(1, config.sampleStride)))
        if indices.last != shapeMeters.count - 1 { indices.append(shapeMeters.count - 1) }
        let allowedMisses = Int(Double(indices.count) * config.maximumMissFraction)
        let points = indices.map { index in
            plane.geo(ShapePoint(x: shapeMeters[index].x * candidate.scale, y: shapeMeters[index].y * candidate.scale))
        }
        let orientationMeters = config.orientationWeight * snapRadius

        var best: AlignedCandidate?
        for component in components {
            var total = 0.0
            var misses = 0
            for (position, point) in points.enumerated() {
                let tangent = tangents[indices[position]]
                if let road = graph.nearestRoad(to: point, strongComponents: strong, componentID: component,
                                                maxDistanceMeters: snapRadius, tangentEast: tangent?.x ?? 0,
                                                tangentNorth: tangent?.y ?? 0,
                                                orientationMeters: tangent == nil ? 0 : orientationMeters) {
                    total += road.cost
                } else {
                    misses += 1
                    total += snapRadius + orientationMeters
                    if misses > allowedMisses { break }
                }
            }
            guard misses <= allowedMisses else { continue }
            let mean = total / Double(points.count)
            if best == nil || mean < best!.meanDistanceMeters {
                best = AlignedCandidate(candidate: candidate, componentID: component, meanDistanceMeters: mean, misses: misses)
            }
        }
        return best
    }

    /// Hill-climbs the placement centre (same scale and component) to lower the
    /// alignment distance; moves that leave the province safe area are rejected.
    static func refine(
        _ start: AlignedCandidate,
        shapeMeters: [ShapePoint],
        tangents: [ShapePoint?],
        graph: RoutingGraph,
        strong: StrongComponents,
        mask: SafeMask?,
        snapRadius: Double,
        config: AlignmentConfig
    ) -> AlignedCandidate {
        guard config.refineInitialMeters > 0 else { return start }
        var best = start
        var step = config.refineInitialMeters
        let directions: [(Double, Double)] = [(1, 0), (-1, 0), (0, 1), (0, -1), (1, 1), (1, -1), (-1, 1), (-1, -1)]
        while step >= config.refineMinimumMeters {
            for _ in 0..<config.refineMaxMovesPerLevel {
                var improved = false
                let plane = LocalPlane(origin: best.candidate.center)
                for (dx, dy) in directions {
                    let center = plane.geo(ShapePoint(x: dx * step, y: dy * step))
                    let moved = PlacementCandidate(index: best.candidate.index, center: center, scale: best.candidate.scale)
                    if let mask {
                        let movedPlane = LocalPlane(origin: center)
                        let inside = shapeMeters.allSatisfy {
                            mask.isSafe(movedPlane.geo(ShapePoint(x: $0.x * moved.scale, y: $0.y * moved.scale)))
                        }
                        if !inside { continue }
                    }
                    if let trial = align(moved, shapeMeters: shapeMeters, tangents: tangents, graph: graph, strong: strong,
                                         components: [best.componentID], snapRadius: snapRadius, config: config),
                       trial.meanDistanceMeters < best.meanDistanceMeters - 0.5 {
                        best = trial
                        improved = true
                        break
                    }
                }
                if !improved { break }
            }
            step /= 2
        }
        return best
    }

    /// Greedy best-first selection with spatial suppression: candidates closer
    /// than `separationMeters` to an already selected one are skipped, so the
    /// finalists are different places, not shifted copies of one place.
    static func selectFinalists(_ aligned: [AlignedCandidate], separationMeters: Double, count: Int) -> [AlignedCandidate] {
        let sorted = aligned.sorted {
            $0.meanDistanceMeters != $1.meanDistanceMeters
                ? $0.meanDistanceMeters < $1.meanDistanceMeters : $0.candidate.index < $1.candidate.index
        }
        var selected: [AlignedCandidate] = []
        for entry in sorted {
            if selected.count == count { break }
            let plane = LocalPlane(origin: entry.candidate.center)
            let tooClose = selected.contains { other in
                other.componentID == entry.componentID
                    && plane.point(other.candidate.center).distance(to: ShapePoint(x: 0, y: 0)) < separationMeters
            }
            if !tooClose { selected.append(entry) }
        }
        return selected
    }
}
