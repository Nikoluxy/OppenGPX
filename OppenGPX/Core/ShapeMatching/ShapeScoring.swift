import Foundation

/// Weights and scales of the 0–100 "shape fit" score. One place for every
/// number; see `docs/SHAPE-MATCHING.md` §6 for the formulas.
///
/// Every component maps to 0...1 (1 = perfect); the score is
/// `100 × Σ wᵢ·sᵢ / Σ wᵢ` over the components that apply (closure only for
/// closed shapes, connector only when the drawing has several strokes).
public struct ShapeScoreConfig: Sendable, Equatable {
    /// Discrete Fréchet distance / shape size; 0 at `frechetScale`.
    public var frechetWeight = 0.45
    public var frechetScale = 0.25
    /// Symmetric Hausdorff distance / shape size; 0 at `hausdorffScale`.
    public var hausdorffWeight = 0.25
    public var hausdorffScale = 0.20
    /// |ln(route length / shape length)|; 0 at `ln(lengthRatioLimit)`.
    public var lengthWeight = 0.10
    public var lengthRatioLimit = 1.6
    /// Route start–end gap / shape size (closed shapes); 0 at `closureScale`.
    public var closureWeight = 0.02
    public var closureScale = 0.05
    /// 1 − spur length share / `spurFractionScale` − `uTurnPenalty` per U-turn.
    public var spurWeight = 0.10
    public var spurFractionScale = 0.10
    public var uTurnPenalty = 0.10
    /// Connector legs between strokes: a low weight and no Fréchet/Hausdorff
    /// contribution. 1 up to a detour of `connectorFreeDetour` (route length /
    /// straight distance), 0 at `connectorMaxDetour`.
    public var connectorWeight = 0.03
    public var connectorFreeDetour = 2.0
    public var connectorMaxDetour = 8.0
    /// Points per curve in the Fréchet / Hausdorff comparison.
    public var comparisonSamples = 128

    public init() {}
}

/// How closely the route follows one drawn stroke (the samples between two connectors).
public struct ShapeStrokeDeviation: Sendable, Equatable {
    /// First and last shape sample of the stroke.
    public let fromSample: Int
    public let toSample: Int
    /// Two-way mean distance and symmetric Hausdorff distance between the placed stroke and its routed legs (m).
    /// A stroke without any routed leg counts as the whole shape size.
    public let meanDeviationMeters: Double
    public let hausdorffMeters: Double
    /// Weight of this stroke in the overall mean: its routed length (its shape length when nothing was routed).
    public let weightMeters: Double
}

/// Raw metrics and normalised sub-scores of one candidate route.
public struct ShapeScoreComponents: Sendable, Equatable {
    /// Shape size used for normalisation: longest side of the placed shape (m).
    public let shapeSizeMeters: Double
    public let frechetMeters: Double
    public let hausdorffMeters: Double
    /// Two-way mean deviation: the average of (mean distance from the route, sampled at equal spacing, to the placed shape) and
    /// (mean distance from the placed shape, sampled the same way, to the route), per drawn stroke (connector legs excluded), in the
    /// local metric plane. Never above `hausdorffMeters` (same samples and curves).
    public let meanDeviationMeters: Double
    /// The deviation of every drawn stroke on its own (what `meanDeviationMeters` and `hausdorffMeters` combine);
    /// text mode groups these by letter.
    public let strokeDeviations: [ShapeStrokeDeviation]
    /// Route length / shape length over the drawn strokes (connectors excluded).
    public let lengthRatio: Double
    /// Distance between the route's start and end (closed shapes), else `nil`.
    public let closureGapMeters: Double?
    public let spurCount: Int
    public let spurLengthMeters: Double
    public let uTurnCount: Int
    /// Worst connector detour (route / straight), `nil` without connectors.
    public let connectorDetour: Double?

    public let frechetScore: Double
    public let hausdorffScore: Double
    public let lengthScore: Double
    public let closureScore: Double?
    public let spurScore: Double
    public let connectorScore: Double?
    /// 0–100.
    public let score: Double
}

enum ShapeScorer {
    /// Scores `routed` against the shape placed with `shapeMeters` (already
    /// scaled, centred on `plane.origin`).
    static func score(
        routed: RoutedShape,
        shape: NormalizedShape,
        shapeMeters: [ShapePoint],
        plane: LocalPlane,
        config: ShapeScoreConfig
    ) -> ShapeScoreComponents {
        let size = max(shapeMeters.map(\.x).max()! - shapeMeters.map(\.x).min()!,
                       shapeMeters.map(\.y).max()! - shapeMeters.map(\.y).min()!, 1)

        // Stroke sample ranges: split at the connector segments.
        var ranges: [ClosedRange<Int>] = []
        var start = 0
        for jump in shape.jumpSegments { ranges.append(start...jump); start = jump + 1 }
        ranges.append(start...(shape.points.count - 1))

        var frechet = 0.0, hausdorff = 0.0
        var routeLength = 0.0, shapeLength = 0.0
        var deviationSum = 0.0, deviationWeight = 0.0
        var strokeDeviations: [ShapeStrokeDeviation] = []
        // A single-sample range is the bend inside a connector made of two jump segments (text mode), not a stroke.
        for range in ranges where range.count > 1 {
            let shapePiece = Array(shapeMeters[range])
            var points: [ShapePoint] = []
            var pieceLength = 0.0
            for leg in routed.legs where !leg.isConnector && leg.fromSample >= range.lowerBound && leg.toSample <= range.upperBound {
                let converted = leg.route.points.map(plane.point)
                points += points.isEmpty ? converted[...] : converted.dropFirst()
                pieceLength += leg.route.lengthMeters
            }
            shapeLength += PlanarGeometry.length(shapePiece)
            routeLength += pieceLength
            guard points.count >= 2, shapePiece.count >= 2 else {
                // A stroke without any routed leg cannot match: worst case.
                frechet = max(frechet, size); hausdorff = max(hausdorff, size)
                let weight = PlanarGeometry.length(shapePiece)
                deviationSum += size * weight; deviationWeight += weight
                strokeDeviations.append(ShapeStrokeDeviation(fromSample: range.lowerBound, toSample: range.upperBound,
                                                             meanDeviationMeters: size, hausdorffMeters: size, weightMeters: weight))
                continue
            }
            let a = ShapeNormalizer.resample(shapePiece, count: config.comparisonSamples)
            let b = ShapeNormalizer.resample(points, count: config.comparisonSamples)
            frechet = max(frechet, PlanarGeometry.discreteFrechet(a, b))
            let strokeHausdorff = PlanarGeometry.hausdorff(a, b)
            hausdorff = max(hausdorff, strokeHausdorff)
            // Two-way mean: the average of the mean distance route -> placed shape and placed shape -> route (the same equally spaced
            // samples as Hausdorff; a route that skips part of the shape is penalised by the second term). Strokes weigh by routed length.
            let strokeMean = PlanarGeometry.twoWayMeanDistance(a, b)
            deviationSum += strokeMean * pieceLength; deviationWeight += pieceLength
            strokeDeviations.append(ShapeStrokeDeviation(fromSample: range.lowerBound, toSample: range.upperBound,
                                                         meanDeviationMeters: strokeMean, hausdorffMeters: strokeHausdorff,
                                                         weightMeters: pieceLength))
        }
        let lengthRatio = shapeLength > 0 ? routeLength / shapeLength : 0

        var closureGap: Double?
        if shape.isClosed, let first = routed.route.points.first, let last = routed.route.points.last {
            closureGap = plane.point(first).distance(to: plane.point(last))
        }

        var worstDetour: Double?
        for leg in routed.legs where leg.isConnector {
            let detour = leg.route.lengthMeters / max(leg.straightMeters, 50)
            worstDetour = max(worstDetour ?? 0, detour)
        }

        let spurLength = routed.spurs.reduce(0) { $0 + $1.lengthMeters }
        let spurFraction = routed.route.lengthMeters > 0 ? spurLength / routed.route.lengthMeters : 0

        func clamp01(_ value: Double) -> Double { min(max(value, 0), 1) }
        let frechetScore = clamp01(1 - frechet / size / config.frechetScale)
        let hausdorffScore = clamp01(1 - hausdorff / size / config.hausdorffScale)
        let lengthScore = lengthRatio > 0 ? clamp01(1 - abs(log(lengthRatio)) / log(config.lengthRatioLimit)) : 0
        let closureScore = closureGap.map { clamp01(1 - $0 / size / config.closureScale) }
        let spurScore = clamp01(1 - spurFraction / config.spurFractionScale - config.uTurnPenalty * Double(routed.uTurnCount))
        let connectorScore = worstDetour.map {
            clamp01(1 - ($0 - config.connectorFreeDetour) / (config.connectorMaxDetour - config.connectorFreeDetour))
        }

        var weighted = config.frechetWeight * frechetScore + config.hausdorffWeight * hausdorffScore
            + config.lengthWeight * lengthScore + config.spurWeight * spurScore
        var weights = config.frechetWeight + config.hausdorffWeight + config.lengthWeight + config.spurWeight
        if let closureScore { weighted += config.closureWeight * closureScore; weights += config.closureWeight }
        if let connectorScore { weighted += config.connectorWeight * connectorScore; weights += config.connectorWeight }

        return ShapeScoreComponents(
            shapeSizeMeters: size, frechetMeters: frechet, hausdorffMeters: hausdorff,
            meanDeviationMeters: deviationWeight > 0 ? deviationSum / deviationWeight : size,
            strokeDeviations: strokeDeviations, lengthRatio: lengthRatio,
            closureGapMeters: closureGap, spurCount: routed.spurs.count, spurLengthMeters: spurLength,
            uTurnCount: routed.uTurnCount, connectorDetour: worstDetour,
            frechetScore: frechetScore, hausdorffScore: hausdorffScore, lengthScore: lengthScore,
            closureScore: closureScore, spurScore: spurScore, connectorScore: connectorScore,
            score: 100 * weighted / weights)
    }
}
