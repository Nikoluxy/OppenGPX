import Foundation

/// Hitting the requested route length (`docs/SHAPE-MATCHING.md` §11). It acts only on `.routeLength` sizing.
/// Drawings use `.drawings` (the default of `ShapeMatchConfig`); text searches use none (`ShapeMatchConfig.forText`:
/// for a text the letter height is the primary size). `LengthControlConfig()` is "no correction".
///
/// The target is always the **displayed** length: the route measured along the display geometry of its edges, which is
/// what the app shows and exports.
public struct LengthControlConfig: Sendable, Equatable {
    /// The correction for drawings: pre-scale by the detour factor, a second pass at a corrected size, a length term in the
    /// final order, and a retry without correction when nothing is found.
    public static let drawings: LengthControlConfig = {
        var config = LengthControlConfig()
        config.footDetourFactor = 1.30
        config.bicycleDetourFactor = 1.35
        config.secondPass = LengthSecondPass(maximumCandidates: 12, tolerance: 0.05, refine: true, keepFirstPass: true)
        config.rankingWeight = 200
        config.rankingTolerance = 0.07
        config.retryUncorrected = true
        return config
    }()

    /// (a) Pre-scale: the shape is placed at `requested size / detour factor`, because a route that follows a shape
    /// comes out longer than the shape. 1 = off. The scale variations apply around the pre-scaled size. The factors of
    /// `.drawings` were measured on a calibration set kept apart from the evaluation set (five shapes, eight provinces, four
    /// sizes, 320 searches): the median of displayed length / (requested length × placement scale) over the best routes.
    public var footDetourFactor = 1.0
    public var bicycleDetourFactor = 1.0
    /// (c) Final order: score points subtracted per unit of `|ln(displayed / requested length)|` (10 % off is about
    /// 0.1 units). 0 = off. The returned score stays the plain shape score.
    public var rankingWeight = 0.0
    /// (c) Lengths within this share of the request cost nothing in the final order, so the shape score alone decides
    /// among them: the penalty is `weight × max(0, |ln ratio| − ln(1 + tolerance))`.
    public var rankingTolerance = 0.0
    /// (b) Second pass: finalists are rescaled by requested / displayed length and routed again. `nil` = off.
    public var secondPass: LengthSecondPass?
    /// When the corrected search returns no suitable route, search once more without any length correction (a route of
    /// the wrong length instead of none).
    public var retryUncorrected = false

    public init() {}

    func detourFactor(for profile: RoutingProfile.Kind) -> Double {
        profile == .foot ? footDetourFactor : bicycleDetourFactor
    }

    /// True when the search differs from one without any correction.
    func corrects(_ profile: RoutingProfile.Kind) -> Bool {
        detourFactor(for: profile) != 1 || needsDisplayLength
    }

    var needsDisplayLength: Bool { rankingWeight != 0 || secondPass != nil }

    /// Score points (c) takes off a route of `ratio` = displayed / requested length.
    func rankingPenalty(ratio: Double) -> Double {
        guard rankingWeight != 0, ratio > 0 else { return 0 }
        return rankingWeight * max(0, abs(log(ratio)) - log(1 + rankingTolerance))
    }
}

/// The second routing pass of `LengthControlConfig`.
public struct LengthSecondPass: Sendable, Equatable {
    /// At most this many finalists are routed again: the best-shaped ones of the first pass (its final order without
    /// the length penalty).
    public var maximumCandidates: Int
    /// A first-pass route already within this share of the requested length is not routed again.
    public var tolerance: Double
    /// Refine the rescaled placement against the roads (small steps) before routing it.
    public var refine: Bool
    /// Keep the first-pass route next to the second one (the final order chooses); otherwise it is replaced.
    public var keepFirstPass: Bool
    /// The rescale factor is clamped to this range.
    public var minimumFactor = 0.5
    public var maximumFactor = 1.5

    public init(maximumCandidates: Int = 40, tolerance: Double = 0, refine: Bool = false, keepFirstPass: Bool = false) {
        self.maximumCandidates = maximumCandidates
        self.tolerance = tolerance
        self.refine = refine
        self.keepFirstPass = keepFirstPass
    }
}

extension RoutingGraph {
    /// Length in metres of `route` along the display geometry of its edges (the routing geometry for a pack without it):
    /// the length the app shows and exports.
    func displayLengthMeters(of route: Route) -> Double {
        var points: [GeoPoint] = []
        for (position, edge) in route.edges.enumerated() {
            appendDisplayGeometry(ofEdge: edge.edgeID, forward: edge.forward, skipFirst: position > 0, to: &points)
        }
        var length = 0.0
        for index in points.indices.dropFirst() { length += GeoMath.haversineMeters(points[index - 1], points[index]) }
        return length
    }
}
