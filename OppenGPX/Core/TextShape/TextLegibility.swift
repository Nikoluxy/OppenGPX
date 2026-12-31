import Foundation

/// How closely the route follows one letter, measured against that letter alone.
public struct LetterLegibility: Sendable, Equatable {
    /// Index into `TextPath.glyphs`.
    public let glyphIndex: Int
    public let character: Character
    /// Two-way mean deviation of the letter's strokes / placed letter height.
    public let meanDeviationRatio: Double
    /// Hausdorff distance of the letter's strokes / placed letter height.
    public let hausdorffRatio: Double

    /// The letter is flagged: it strays so far that it is unlikely to be read. A letter that is not flagged is
    /// **not** thereby readable (see `TextLegibility`).
    public var exceedsLimits: Bool {
        meanDeviationRatio > TextLegibility.maximumMeanDeviationRatio
            || hausdorffRatio > TextLegibility.maximumHausdorffRatio
    }

    /// How far the letter is from the flag limits: 1 exactly at a limit, 2 at twice the limit (the larger of the two
    /// ratios). A letter without any routed stroke is infinite.
    public var badness: Double {
        max(meanDeviationRatio / TextLegibility.maximumMeanDeviationRatio,
            hausdorffRatio / TextLegibility.maximumHausdorffRatio)
    }
}

/// Per-letter legibility of a matched text.
///
/// The numbers are the scorer's per-stroke deviations (`ShapeScoreComponents.strokeDeviations`, the same code as the
/// overall deviation) grouped by letter: the mean weighted like the overall mean, the Hausdorff distance as the
/// largest of the letter's strokes, both divided by the placed letter height. Connectors are not part of any letter,
/// so a connector that changes how a letter looks is not seen here.
///
/// The thresholds are from a blind reading test of 160 routed letters shown alone, read by an AI model (not by
/// people): beyond them 2 of 47 letters were identified, within them 28 of 113. So the flag catches
/// letters that are very unlikely to be read; it cannot promise that the others can. Lost or confused marks (dots,
/// breve, cedilla) are small against the letter height and mostly go unflagged.
public enum TextLegibility {
    public static let maximumMeanDeviationRatio = 0.09
    public static let maximumHausdorffRatio = 0.40

    /// One entry per letter, in reading order. `letterHeightMeters` is the nominal height of the search; the
    /// result's scale variation is applied here.
    public static func letters(of text: TextShape, result: ShapeMatchResult, letterHeightMeters: Double) -> [LetterLegibility] {
        letters(of: text, strokes: result.components.strokeDeviations,
                placedLetterHeightMeters: letterHeightMeters * result.placement.scale)
    }

    static func letters(of text: TextShape, strokes: [ShapeStrokeDeviation],
                        placedLetterHeightMeters height: Double) -> [LetterLegibility] {
        guard height > 0 else { return [] }
        return text.path.glyphs.indices.map { index in
            // A stroke never crosses letters: the connector between two letters ends it.
            let own = strokes.filter { text.segmentGlyphs[$0.fromSample] == index }
            let weight = own.reduce(0) { $0 + $1.weightMeters }
            let mean = weight > 0 ? own.reduce(0) { $0 + $1.meanDeviationMeters * $1.weightMeters } / weight : .infinity
            let hausdorff = own.map(\.hausdorffMeters).max() ?? .infinity
            return LetterLegibility(glyphIndex: index, character: text.path.glyphs[index].character,
                                    meanDeviationRatio: mean / height, hausdorffRatio: hausdorff / height)
        }
    }

    /// Legibility-aware ranking (the default of every text search, weight
    /// `ShapeMatchConfig.textRankingWeight`; drawings never use it): the penalty the matcher subtracts from a routed
    /// candidate's score to order the final results, `weight` score points per unit of the worst letter's `badness`
    /// (capped at `cap`, so one lost letter cannot outweigh everything). Pass it as `ShapeMatcher.match(rankingPenalty:)`.
    public static func rankingPenalty(for text: TextShape, letterHeightMeters: Double, weight: Double,
                                      cap: Double = 3) -> @Sendable (ShapeScoreComponents, ShapePlacement) -> Double {
        { components, placement in
            let letters = Self.letters(of: text, strokes: components.strokeDeviations,
                                       placedLetterHeightMeters: letterHeightMeters * placement.scale)
            let worst = letters.map(\.badness).filter { !$0.isNaN }.max() ?? cap
            return weight * min(worst, cap)
        }
    }

    /// The ranking penalty of a text search in the app: `rankingPenalty` with `ShapeMatchConfig.textRankingWeight`.
    public static func defaultRankingPenalty(for text: TextShape, letterHeightMeters: Double)
        -> @Sendable (ShapeScoreComponents, ShapePlacement) -> Double {
        rankingPenalty(for: text, letterHeightMeters: letterHeightMeters, weight: ShapeMatchConfig.textRankingWeight)
    }
}
